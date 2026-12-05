import json
import unittest
from unittest.mock import Mock, patch
from uuid import UUID

import requests
from main import GCSBoards, InvalidBoard, create_app, device_lookup, parse_board
from roster_boards import board_id, roster_boards
from test_board import MemoryStore, ROOKIE, SLUGGER


class GlobalBoards(unittest.TestCase):
    def setUp(self):
        self.store = MemoryStore()
        self.board = board_id("target", "version")
        self.url = "/v2/boards/" + self.board
        devices = {"phone-a": str(UUID(int=21)), "phone-b": str(UUID(int=22))}
        self.client = create_app(self.store, devices=devices.get, allowed_boards={self.board}).test_client()

    def request(self, phone, method, participant=None, score=None):
        path = self.url
        card = None
        if participant:
            path += "/players/" + participant
            card = {"nickname": "Fan", "score": score}
        return self.client.open(path, method=method, headers={"Authorization": "Bearer " + phone}, json=card)

    def test_authenticated_global_board_across_devices_and_score_ownership(self):
        self.assertEqual(self.request("unknown", "GET").status_code, 401)
        self.assertEqual(self.request("phone-a", "PUT", ROOKIE, 0.82).status_code, 200)
        self.assertEqual(self.request("phone-b", "PUT", SLUGGER, 0.93).status_code, 200)
        self.assertEqual(self.request("phone-b", "PUT", ROOKIE, 1.0).status_code, 403)
        self.assertEqual(self.request("phone-a", "PUT", ROOKIE, 0.51).status_code, 200)
        for token in ("phone-a", "phone-b"):
            rows = self.request(token, "GET").json["rows"]
            self.assertEqual([row["score"] for row in rows], [0.93, 0.82])
            self.assertEqual([row["rank"] for row in rows], [1, 2])
            self.assertTrue(all(set(row) == {"participantID", "nickname", "score", "rank"} for row in rows))
        response = self.client.put("/v2/boards/" + "ab"*32 + "/players/" + ROOKIE,
                                   headers={"Authorization": "Bearer phone-a"}, json={"nickname": "Fan", "score": 1})
        self.assertEqual(response.status_code, 404)

    def test_storage_namespace_and_owner_integrity(self):
        bucket = Mock()
        store = GCSBoards(bucket, global_board=True)
        store.write(self.board, 0, {})
        bucket.blob.assert_called_once_with("competition/v1/global-v2/" + self.board + ".json")
        with self.assertRaises(InvalidBoard):
            parse_board(json.dumps({"schemaVersion": 2, "players": {ROOKIE: {"nickname":"Fan", "score":0.6}}}),
                        global_board=True)

    def test_both_sides_of_a_met_share_the_board(self):
        manifest = json.dumps({"players":[{"playerID":"one","side":"L","id":"ref-1"},
                                          {"playerID":"one","side":"R","id":"ref-2"},
                                          {"playerID":"two","side":"L","id":"ref-3"}]}).encode()
        self.assertEqual(set(roster_boards(manifest)), {"one", "two"})
        self.assertNotEqual(board_id("one","a"), board_id("one","b"))

    @patch("main.fetch_id_token", return_value="scoped-service-token")
    @patch("main.requests.post")
    def test_identity_headers_and_transient_iam_denials(self, post, id_token):
        url = "https://device-broker.example"
        lookup = device_lookup(url)
        post.return_value = Mock(status_code=200, headers={"Content-Type":"application/json"})
        post.return_value.json.return_value = {"deviceID":str(UUID(int=42))}
        self.assertEqual(lookup("device-access"), str(UUID(int=42)))
        self.assertEqual(id_token.call_args.args[1], url)
        self.assertEqual(post.call_args.args[0], url + "/v2/device/check")
        self.assertEqual(post.call_args.kwargs["headers"], {"Authorization":"Bearer device-access",
                                                             "X-Serverless-Authorization":"Bearer scoped-service-token"})
        self.assertFalse(post.call_args.kwargs["allow_redirects"])
        post.return_value.status_code = 401
        self.assertIsNone(lookup("revoked"))
        post.return_value.status_code = 403
        post.return_value.headers = {"Content-Type":"text/html"}
        with self.assertRaises(requests.RequestException):
            lookup("valid-device")


if __name__ == "__main__":
    unittest.main()
