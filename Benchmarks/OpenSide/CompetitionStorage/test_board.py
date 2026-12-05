import hashlib
import json
import threading
import unittest
from concurrent.futures import ThreadPoolExecutor
from unittest.mock import MagicMock
from uuid import UUID, uuid4

from google.api_core.exceptions import NotFound, PreconditionFailed

from main import GCSBoards, InvalidBoard, MAX_PLAYERS, StaleGeneration, create_app


BASE = "/v1/boards/" + "ab" * 32
HEADER = {"Authorization": "Bearer test-room"}
TOKEN_DIGEST = hashlib.sha256(b"test-room").hexdigest()
ROOKIE = "aa000000-0000-4000-8000-000000000001"
SLUGGER = "aa000000-0000-4000-8000-000000000002"


class MemoryStore:
    def __init__(self):
        self.generation = 0
        self.players = {}
        self.first_read_barrier = None
        self.lock = threading.Lock()
        self.conflicts = 0

    def read(self, board_id):
        with self.lock:
            generation, result = self.generation, dict(self.players)
        if self.first_read_barrier and generation == 0:
            self.first_read_barrier.wait(timeout=5)
        return generation, result

    def write(self, board_id, generation, players):
        with self.lock:
            if self.generation != generation:
                self.conflicts += 1
                raise StaleGeneration
            self.generation += 1
            self.players = dict(players)


class TestBoards(unittest.TestCase):
    def setUp(self):
        self.store = MemoryStore()
        self.app = create_app(self.store, TOKEN_DIGEST)
        self.client = self.app.test_client()

    def put(self, client, player, nickname, score):
        return client.put(f"{BASE}/players/{player}", headers=HEADER, json={"nickname": nickname, "score": score})

    def test_private_board_and_empty_probe(self):
        self.assertEqual(self.client.get(BASE).status_code, 401)
        self.assertEqual(self.client.get(BASE, headers={"Authorization": "Bearer wrong"}).status_code, 401)
        self.assertEqual(self.client.put(f"{BASE}/players/{ROOKIE}", json={}).status_code, 401)
        response = self.client.get(BASE, headers=HEADER)
        self.assertEqual(response.get_json(), {"rows": []})
        self.assertIn("no-store", response.headers["Cache-Control"])
        self.assertEqual(self.store.generation, 0)

    def test_exact_ties_unrounded_order_and_retries(self):
        self.put(self.client, SLUGGER.upper(), "Slugger", 0.9134)
        self.put(self.client, ROOKIE, " Rookie ", 0.9134)
        third = str(uuid4())
        rows = self.put(self.client, third, "Fan", 0.9133).get_json()["rows"]
        self.assertEqual([r["rank"] for r in rows], [1, 1, 3])
        self.assertEqual([r["participantID"] for r in rows], [ROOKIE, SLUGGER, third])
        self.assertEqual(rows[0]["nickname"], "Rookie")
        generation = self.store.generation
        for score in (0.9134, 0.88):
            self.assertEqual(self.put(self.client, ROOKIE, "Rookie", score).get_json()["rows"], rows)
        self.assertEqual(self.store.generation, generation)
        rows = self.put(self.client, third, "Fan", 0.97).get_json()["rows"]
        self.assertEqual([r["rank"] for r in rows], [1, 2, 2])
        self.assertEqual(rows[0]["participantID"], third)

    def test_two_phones_read_empty_then_update_concurrently(self):
        self.store.first_read_barrier = threading.Barrier(2)
        def post(player, nickname, score):
            with self.app.test_client() as client:
                return self.put(client, player, nickname, score).status_code
        with ThreadPoolExecutor(max_workers=2) as pool:
            statuses = list(pool.map(post, (ROOKIE, SLUGGER), ("Rookie", "Slugger"), (0.873, 0.910)))
        self.assertEqual(statuses, [200, 200])
        self.assertEqual(self.store.conflicts, 1)
        self.assertEqual([r["nickname"] for r in self.client.get(BASE, headers=HEADER).get_json()["rows"]],
                         ["Slugger", "Rookie"])

    def test_reject_invalid_score_large_body_and_full_board(self):
        for score in (None, True, float("nan"), float("inf"), -1.01, 1.001, "0.99"):
            self.assertEqual(self.put(self.client, ROOKIE, "Fan", score).status_code, 400)
        for name in ("  ", "too\nlong", "x" * 41):
            self.assertEqual(self.put(self.client, ROOKIE, name, 0.8).status_code, 400)
        self.assertEqual(self.put(self.client, ROOKIE, "x" * 8000, 0.8).status_code, 413)
        self.assertEqual(self.client.get("/v1/boards/../bucket", headers=HEADER).status_code, 404)
        self.assertEqual(self.client.get("/v1/boards/random", headers=HEADER).status_code, 400)
        self.assertEqual(self.store.generation, 0)
        self.store.players = {str(UUID(int=i)): {"nickname": "Fan", "score": 0.8} for i in range(MAX_PLAYERS)}
        self.assertEqual(self.put(self.client, ROOKIE, "More", 0.91).status_code, 409)
        self.assertEqual(self.put(self.client, str(UUID(int=1)), "Fan", 0.99).status_code, 200)

    def test_permanent_conflict_is_bounded(self):
        self.store.write = MagicMock(side_effect=StaleGeneration)
        response = self.put(self.client, ROOKIE, "Rookie", 0.9)
        self.assertEqual(response.status_code, 503)
        self.assertEqual(response.headers["Retry-After"], "1")
        self.assertGreater(self.store.write.call_count, 1)
        self.assertLess(self.store.write.call_count, 10)

    def test_storage_preconditions_pin_download_and_guard_creation(self):
        bucket = MagicMock()
        store = GCSBoards(bucket)
        bucket.get_blob.return_value = None
        self.assertEqual(store.read("example"), (0, {}))
        store.write("example", 0, {})
        self.assertEqual(bucket.blob.return_value.upload_from_string.call_args.kwargs["if_generation_match"], 0)
        blob = MagicMock(size=75, generation=121)
        bucket.get_blob.return_value = blob
        blob.download_as_bytes.return_value = json.dumps({"schemaVersion": 1, "players": {}}).encode()
        self.assertEqual(store.read("example"), (121, {}))
        self.assertEqual(blob.download_as_bytes.call_args.kwargs["if_generation_match"], 121)
        for error in (NotFound("expired"), PreconditionFailed("stale")):
            blob.download_as_bytes.side_effect = error
            with self.assertRaises(StaleGeneration):
                store.read("example")
        bucket.blob.return_value.upload_from_string.side_effect = PreconditionFailed("stale")
        with self.assertRaises(StaleGeneration):
            store.write("example", 121, {})

    def test_existing_bad_file_is_preserved(self):
        self.store.read = MagicMock(side_effect=InvalidBoard)
        self.store.write = MagicMock()
        self.assertEqual(self.put(self.client, ROOKIE, "Rookie", 0.90).status_code, 503)
        self.store.write.assert_not_called()


if __name__ == "__main__":
    unittest.main()
