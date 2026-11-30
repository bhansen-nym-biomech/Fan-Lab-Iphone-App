"""Exchange a revocable, device-specific enrollment for a short-lived upload form."""

import base64
from datetime import timedelta
import hashlib
import os
import re
from urllib.parse import quote

from flask import Flask, jsonify, request
import google.auth
from google.auth.transport.requests import AuthorizedSession
from requests.exceptions import RequestException

from policy import signed_grant

app = Flask(__name__)
app.config["MAX_CONTENT_LENGTH"] = 1024
bucket = os.environ["CAPTURE_BUCKET"]
registry = os.environ["ENROLLMENT_BUCKET"]
signer = os.environ["SIGNING_ACCOUNT"]
credentials, _ = google.auth.default(scopes=["https://www.googleapis.com/auth/cloud-platform"])


@app.after_request
def private_response(response):
    response.headers["Cache-Control"] = "no-store"
    return response


@app.post("/v1/upload-grant")
def exchange():
    match = re.fullmatch(r"Bearer ([A-Za-z0-9_-]{43})", request.headers.get("Authorization", ""))
    if not match:
        return jsonify(error="invalid_enrollment"), 401
    digest = hashlib.sha256(match.group(1).encode("ascii")).hexdigest()
    path = quote(f"devices/{digest}.json", safe="")
    record_url = f"https://storage.googleapis.com/storage/v1/b/{registry}/o/{path}"
    sign_url = f"https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/{signer}:signBlob"

    try:
        with AuthorizedSession(credentials) as session:
            record = session.get(record_url, params={"alt": "media"}, timeout=8)
            if record.status_code == 404:
                return jsonify(error="invalid_enrollment"), 401
            record.raise_for_status()
            enrollment = record.json()
            if not enrollment.get("active", False):
                return jsonify(error="invalid_enrollment"), 401

            def sign(payload):
                response = session.post(sign_url, json={
                    "payload": base64.b64encode(payload).decode("ascii"),
                }, timeout=8)
                response.raise_for_status()
                return base64.b64decode(response.json()["signedBlob"], validate=True)

            grant = signed_grant(bucket, signer, enrollment["deviceID"], sign, timedelta(minutes=15))
        return jsonify(grant)
    except (RequestException, google.auth.exceptions.GoogleAuthError, KeyError, ValueError):
        return jsonify(error="upload_service_unavailable"), 503
