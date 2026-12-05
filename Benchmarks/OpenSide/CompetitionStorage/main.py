"""Private GCS standings for current global challenges and the legacy room service."""

import hashlib
import hmac
import json
import os
import re
import unicodedata
from urllib.parse import urlsplit
from uuid import UUID

from flask import Flask, jsonify, request
from google.api_core.exceptions import GoogleAPIError, NotFound, PreconditionFailed
from google.auth.exceptions import GoogleAuthError
from google.auth.transport.requests import Request
from google.cloud import storage
from google.oauth2.id_token import fetch_id_token
import requests


MAX_PLAYERS = 250
GLOBAL_MAX_PLAYERS = 5000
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


def parse_board(data, *, global_board=False):
    try:
        record = json.loads(data)
        players = record["players"]
        schema = 2 if global_board else 1
        limit = GLOBAL_MAX_PLAYERS if global_board else MAX_PLAYERS
        if record["schemaVersion"] != schema or not isinstance(players, dict) or len(players) > limit:
            raise InvalidBoard
        for player_id, card in players.items():
            scorecard = card
            if global_board:
                if (not isinstance(card, dict) or set(card) != {"owner", "nickname", "score"}
                        or not isinstance(card["owner"], str) or str(UUID(card["owner"])) != card["owner"]):
                    raise InvalidBoard
                scorecard = {key: card[key] for key in ("nickname", "score")}
            if str(UUID(player_id)) != player_id or not valid_scorecard(scorecard):
                raise InvalidBoard
        return players
    except (TypeError, ValueError, KeyError, UnicodeError) as error:
        raise InvalidBoard from error


class GCSBoards:
    def __init__(self, bucket, *, global_board=False):
        self.bucket = bucket
        self.global_board = global_board
        # Existing runtime IAM is scoped to competition/v1. Legacy routes accept only hex, never a subpath.
        self.prefix = "competition/v1/global-v2" if global_board else "competition/v1"

    def read(self, board_id):
        key = f"{self.prefix}/{board_id}.json"
        blob = self.bucket.get_blob(key, timeout=5, retry=None)
        if blob is None:
            return 0, {}
        if blob.size is None or blob.size > (2 * 1024 * 1024 if self.global_board else 256 * 1024):
            raise InvalidBoard
        generation = int(blob.generation)
        try:
            data = blob.download_as_bytes(if_generation_match=generation, timeout=5, retry=None)
        except (NotFound, PreconditionFailed) as error:
            raise StaleGeneration from error
        return generation, parse_board(data, global_board=self.global_board)

    def write(self, board_id, generation, players):
        blob = self.bucket.blob(f"{self.prefix}/{board_id}.json")
        blob.cache_control = "private, no-store"
        data = json.dumps({"schemaVersion": 2 if self.global_board else 1, "players": players},
                          ensure_ascii=False, allow_nan=False, separators=(",", ":"))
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
        rows.append({"participantID": player_id, "nickname": card["nickname"], "score": card["score"], "rank": rank})
    return {"rows": rows}


def device_lookup(origin):
    parts = urlsplit(origin)
    if (parts.scheme != "https" or not parts.hostname or parts.username or parts.password
            or parts.path not in ("", "/") or parts.query or parts.fragment):
        raise ValueError("A trusted HTTPS device broker origin is required")
    audience = origin.rstrip("/")
    url = audience + "/v2/device/check"

    def lookup(token):
        invoker_token = fetch_id_token(Request(), audience)
        response = requests.post(url, headers={"Authorization": "Bearer " + token,
                                 "X-Serverless-Authorization": "Bearer " + invoker_token},
                                 allow_redirects=False, timeout=(3, 6))
        if response.status_code in (401, 403) and response.headers.get("Content-Type", "").startswith("application/json"):
            return None
        if response.status_code != 200:
            raise requests.RequestException("Device verification unavailable")
        return str(UUID(response.json()["deviceID"]))

    return lookup


def create_app(store=None, token_sha256=None, *, devices=None, allowed_boards=None):
    app = Flask(__name__)
    app.config["MAX_CONTENT_LENGTH"] = 2048
    global_mode = devices is not None or os.environ.get("COMPETITION_MODE") == "global"
    if global_mode:
        if devices is None:
            devices = device_lookup(os.environ["DEVICE_BROKER_ORIGIN"])
        if allowed_boards is None:
            allowed_boards = set(os.environ["COMPETITION_BOARDS"].split(";"))
        if not allowed_boards or not all(re.fullmatch(r"[0-9a-f]{64}", value) for value in allowed_boards):
            raise ValueError("Supply the exact eligible roster board IDs")
    else:
        if token_sha256 is None:
            token_sha256 = os.environ["COMPETITION_TOKEN_SHA256"]
        if not re.fullmatch(r"[0-9a-f]{64}", token_sha256):
            raise ValueError("COMPETITION_TOKEN_SHA256 must be a lowercase SHA-256 digest")
    if store is None:
        store = GCSBoards(storage.Client().bucket(os.environ["COMPETITION_BUCKET"]), global_board=global_mode)

    @app.before_request
    def authenticate():
        bearer = request.headers.get("Authorization", "").partition(" ")
        if bearer[0].lower() != "bearer" or not bearer[2] or len(bearer[2]) > 512:
            return jsonify(error="access_required"), 401
        if global_mode:
            try:
                owner = devices(bearer[2])
            except (requests.RequestException, GoogleAuthError, ValueError, KeyError, TypeError):
                return jsonify(error="verification_unavailable"), 503
            if not owner:
                return jsonify(error="access_required"), 401
            request.environ["metsmocap.device"] = owner
        elif not hmac.compare_digest(hashlib.sha256(bearer[2].encode()).hexdigest(), token_sha256):
            return jsonify(error="access_required"), 401

    @app.after_request
    def no_cache(response):
        response.headers["Cache-Control"] = "private, no-store"
        return response

    base = "/v2/boards" if global_mode else "/v1/boards"
    @app.get(base + "/<board_id>")
    @app.put(base + "/<board_id>/players/<uuid:participant_id>")
    def board(board_id, participant_id=None):
        if not re.fullmatch(r"[0-9a-fA-F]{64}", board_id):
            return jsonify(error="invalid_board"), 400
        board_id = board_id.lower()
        if global_mode and board_id not in allowed_boards:
            return jsonify(error="unknown_target"), 404
        if participant_id is not None:
            card = request.get_json(silent=True)
            if not valid_scorecard(card):
                return jsonify(error="invalid_score"), 400
            card["nickname"] = card["nickname"].strip()
            participant_id = str(participant_id)
            if global_mode:
                card["owner"] = request.environ["metsmocap.device"]

        for _ in range(MAX_WRITES):
            try:
                generation, players = store.read(board_id)
                if participant_id is not None:
                    previous = players.get(participant_id)
                    if global_mode and previous is not None and previous["owner"] != card["owner"]:
                        return jsonify(error="other_device"), 403
                    if previous is None and len(players) >= (GLOBAL_MAX_PLAYERS if global_mode else MAX_PLAYERS):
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
