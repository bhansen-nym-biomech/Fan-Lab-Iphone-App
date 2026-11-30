import base64
import hashlib
import json
import os
import unittest
from unittest.mock import MagicMock, patch

with patch.dict(os.environ, {
    "CAPTURE_BUCKET": "test-footage",
    "ENROLLMENT_BUCKET": "test-registry",
    "SIGNING_ACCOUNT": "test@example.invalid",
}), patch("google.auth.default", return_value=(None, None)):
    import main


class BrokerTests(unittest.TestCase):
    def setUp(self):
        self.client = main.app.test_client()
        self.token = "A" * 43
        self.headers = {"Authorization": "Bearer " + self.token}
        self.session = MagicMock()
        self.session.__enter__.return_value = self.session
        context = patch.object(main, "AuthorizedSession", return_value=self.session)
        context.start()
        self.addCleanup(context.stop)

    def test_missing_or_malformed_token_does_not_query_registry(self):
        for headers in ({}, {"Authorization": "Bearer invalid"}):
            response = self.client.post("/v1/upload-grant", headers=headers)
            self.assertEqual(response.status_code, 401)
        self.session.get.assert_not_called()
        self.session.post.assert_not_called()

    def test_unknown_or_revoked_enrollment_cannot_mint(self):
        response = self.session.get.return_value
        for status in (404, 200):
            response.status_code = status
            response.json.return_value = {"active": False}
            result = self.client.post("/v1/upload-grant", headers=self.headers)
            self.assertEqual(result.status_code, 401)
        self.session.post.assert_not_called()

    def test_server_binds_prefix_type_size_and_bucket_to_known_device(self):
        device = "1d9cc746-9375-4f96-8b5d-b70d714e8451"
        record = self.session.get.return_value
        record.status_code = 200
        record.json.return_value = {"active": True, "deviceID": device}
        self.session.post.return_value.json.return_value = {"signedBlob": "c2ln"}
        result = self.client.post("/v1/upload-grant", headers=self.headers,
                                  json={"bucket": "untrusted", "prefix": "captures/someone-else/"})
        self.assertEqual(result.status_code, 200)
        self.assertEqual(result.headers["Cache-Control"], "no-store")
        fields = result.json["fields"]
        conditions = json.loads(base64.b64decode(fields["policy"]))["conditions"]
        self.assertIn({"bucket": "test-footage"}, conditions)
        self.assertIn({"Content-Type": "video/quicktime"}, conditions)
        self.assertIn(["starts-with", "$key", f"captures/{device}/"], conditions)
        self.assertIn(["content-length-range", 1, 64 * 1024 * 1024], conditions)
        digest = hashlib.sha256(self.token.encode("ascii")).hexdigest()
        self.assertIn(digest, self.session.get.call_args.args[0])
        self.assertNotIn(self.token, self.session.get.call_args.args[0])
        signed = base64.b64decode(self.session.post.call_args.kwargs["json"]["payload"])
        self.assertEqual(signed, fields["policy"].encode("ascii"))


if __name__ == "__main__":
    unittest.main()
