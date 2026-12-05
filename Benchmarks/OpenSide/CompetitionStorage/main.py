"""Private, invite-only competition standings for MetsMocap."""

import hashlib
import hmac
import json
import os
import re
import unicodedata
from uuid import UUID

from flask import Flask, jsonify, request
from google.api_core.exceptions import GoogleAPIError, NotFound, PreconditionFailed
from google.auth.exceptions import GoogleAuthError
from google.cloud import storage


MAX_PLAYERS = 250
MAX_WRITES = 6


class StaleGeneration(Exception):
    """Another phone published a new generation during this request."""


class InvalidBoard(Exception):
    """An unexpected stored format must never be overwritten."""


def valid_scorecard(value):
    if not isinstance(value, dict) or set(value) != {"nickname", "score"}:
        return False
    name = value["nickname"]
    return (isinstance(name, str) and 0 < len(name.strip()) <= 40
            and all(unicodedata.category(c) not in ("Cc", "Cs") for c in name)
            and type(value["score"]) in (int, float) and -1 <= value["score"] <= 1)


def parse_board(data):
    try:
        record = json.loads(data)
        players = record["players"]
        if record["schemaVersion"] != 1 or not isinstance(players, dict) or len(players) > MAX_PLAYERS:
            raise InvalidBoard
        for player_id, card in players.items():
            if str(UUID(player_id)) != player_id or not valid_scorecard(card):
                raise InvalidBoard
        return players
    except (TypeError, ValueError, KeyError, UnicodeError) as error:
        raise InvalidBoard from error


class GCSBoards:
    def __init__(self, bucket):
        self.bucket = bucket

    def read(self, board_id):
        key = f"competition/v1/{board_id}.json"
        blob = self.bucket.get_blob(key, timeout=5, retry=None)
        if blob is None:
            return 0, {}
        if blob.size is None or blob.size > 256 * 1024:
            raise InvalidBoard
        generation = int(blob.generation)
        try:
            data = blob.download_as_bytes(if_generation_match=generation, timeout=5, retry=None)
        except (NotFound, PreconditionFailed) as error:
            raise StaleGeneration from error
        return generation, parse_board(data)

    def write(self, board_id, generation, players):
        blob = self.bucket.blob(f"competition/v1/{board_id}.json")
        blob.cache_control = "private, no-store"
        data = json.dumps({"schemaVersion": 1, "players": players}, ensure_ascii=False, allow_nan=False)
        try:
            blob.upload_from_string(data, content_type="application/json", if_generation_match=generation,
                                    timeout=5, retry=None)
        except PreconditionFailed as error:
            raise StaleGeneration from error


def standings(players):
    rows = []
    previous_score = None
    for player_id, card in sorted(players.items(), key=lambda item: (-item[1]["score"], item[0])):
        if card["score"] != previous_score:
            rank = len(rows) + 1
            previous_score = card["score"]
        rows.append({"participantID": player_id, **card, "rank": rank})
    return {"rows": rows}


def create_app(store=None, token_sha256=None):
    app = Flask(__name__)
    app.config["MAX_CONTENT_LENGTH"] = 2048
    if token_sha256 is None:
        token_sha256 = os.environ["COMPETITION_TOKEN_SHA256"]
    if not re.fullmatch(r"[0-9a-f]{64}", token_sha256):
        raise ValueError("COMPETITION_TOKEN_SHA256 must be a lowercase SHA-256 digest")
    if store is None:
        store = GCSBoards(storage.Client().bucket(os.environ["COMPETITION_BUCKET"]))

    @app.before_request
    def authenticate():
        bearer = request.headers.get("Authorization", "").partition(" ")
        if (bearer[0].lower() != "bearer" or not bearer[2]
                or not hmac.compare_digest(hashlib.sha256(bearer[2].encode()).hexdigest(), token_sha256)):
            return jsonify(error="access_required"), 401

    @app.after_request
    def no_cache(response):
        response.headers["Cache-Control"] = "private, no-store"
        return response

    @app.get("/v1/boards/<board_id>")
    @app.put("/v1/boards/<board_id>/players/<uuid:participant_id>")
    def board(board_id, participant_id=None):
        if not re.fullmatch(r"[0-9a-fA-F]{64}", board_id):
            return jsonify(error="invalid_board"), 400
        board_id = board_id.lower()
        if participant_id is not None:
            card = request.get_json(silent=True)
            if not valid_scorecard(card):
                return jsonify(error="invalid_score"), 400
            card["nickname"] = card["nickname"].strip()
            participant_id = str(participant_id)

        for _ in range(MAX_WRITES):
            try:
                generation, players = store.read(board_id)
                if participant_id is not None:
                    previous = players.get(participant_id)
                    if previous is None and len(players) >= MAX_PLAYERS:
                        return jsonify(error="board_full"), 409
                    if previous is None or card["score"] > previous["score"]:
                        players[participant_id] = card
                        store.write(board_id, generation, players)
                return jsonify(standings(players))
            except StaleGeneration:
                continue
            except (GoogleAPIError, GoogleAuthError, InvalidBoard):
                app.logger.error("Competition board storage unavailable")
                return jsonify(error="storage_unavailable"), 503
        return jsonify(error="board_busy"), 503, {"Retry-After": "1"}

    return app
