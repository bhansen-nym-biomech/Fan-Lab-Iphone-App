"""Run only on the simulator Mac. Forward known app routes to the two IAM-private preview services."""
import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import re
import subprocess
import threading
import time
from urllib.error import HTTPError
from urllib.request import Request, urlopen

class Identity:
    def __init__(self):
        self.lock = threading.Lock()
        self.token = ""
        self.until = 0

    def get(self):
        with self.lock:
            if time.monotonic() >= self.until:
                self.token = subprocess.check_output(
                    [os.environ.get("GCLOUD", "gcloud"), "auth", "print-identity-token"],
                    text=True, stderr=subprocess.DEVNULL, timeout=20
                ).strip()
                self.until = time.monotonic() + 1200
            return self.token

class Relay(BaseHTTPRequestHandler):
    def do_POST(self): self.forward()
    def do_GET(self): self.forward()
    def do_PUT(self): self.forward()

    def log_message(self, fmt, *args):
        pass  # Headers, object session URLs and enrollment credentials are private.

    def forward(self):
        if self.headers.get("Host") != f"127.0.0.1:{self.server.server_port}" or self.headers.get("Origin"):
            return self.send_error(403)
        if self.path in ("/v2/device/check", "/v2/captures/upload") and self.command == "POST":
            origin = self.server.capture
        elif self.command == "GET" and re.fullmatch(r"/v2/boards/[a-f0-9]{64}", self.path):
            origin = self.server.board
        elif self.command == "PUT" and re.fullmatch(r"/v2/boards/[a-f0-9]{64}/players/[a-f0-9-]{36}", self.path):
            origin = self.server.board
        else:
            return self.send_error(404)
        try:
            size = int(self.headers.get("Content-Length", 0))
            if size < 0 or size > 65536: return self.send_error(413)
            headers = {"Content-Type":"application/json", "X-Serverless-Authorization":"Bearer " + self.server.identity.get()}
            auth = self.headers.get("Authorization")
            if auth: headers["Authorization"] = auth
            body = self.rfile.read(size) if size else (b"" if self.command != "GET" else None)
            req = Request(origin + self.path, headers=headers, data=body, method=self.command)
            try:
                result = urlopen(req, timeout=30)
            except HTTPError as error: result = error
            with result:
                payload = result.read(2 << 20)
                self.send_response(result.status)
                self.send_header("Content-Type", result.headers.get_content_type())
                self.send_header("Content-Length", str(len(payload)))
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                self.wfile.write(payload)
        except (ValueError, OSError, subprocess.SubprocessError):
            self.send_error(503)

if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--port", type=int, default=18743)
    p.add_argument("--capture-origin", required=True)
    p.add_argument("--board-origin", required=True)
    args = p.parse_args()
    for origin in [args.capture_origin, args.board_origin]:
        if not re.fullmatch(r"https://[a-zA-Z0-9.-]+\.run\.app", origin): p.error("Expected a Cloud Run HTTPS origin.")
    srv = ThreadingHTTPServer(("127.0.0.1", args.port), Relay)
    srv.capture = args.capture_origin
    srv.board = args.board_origin
    srv.identity = Identity()
    srv.serve_forever()
