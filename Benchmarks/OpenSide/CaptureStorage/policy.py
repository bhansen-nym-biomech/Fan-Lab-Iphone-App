"""Create a GCS V4 signed form for one installation's camera clips."""

import base64
from datetime import datetime, timedelta, timezone
import json
from uuid import UUID


def signed_grant(bucket, signer, device_id, sign, lifetime):
    device = str(UUID(device_id))
    prefix = f"captures/{device}/"
    now = datetime.now(timezone.utc)
    expiry = (now + lifetime).strftime("%Y-%m-%dT%H:%M:%SZ")
    if not timedelta(seconds=1) <= lifetime <= timedelta(hours=12):
        raise ValueError("Grant lifetime must be positive and at most 12 hours")
    fields = {
        "Content-Type": "video/quicktime",
        "success_action_status": "201",
        "x-goog-algorithm": "GOOG4-RSA-SHA256",
        "x-goog-credential": f"{signer}/{now:%Y%m%d}/auto/storage/goog4_request",
        "x-goog-date": now.strftime("%Y%m%dT%H%M%SZ"),
    }
    conditions = [{key: value} for key, value in fields.items()]
    conditions.extend([
        {"bucket": bucket},
        ["starts-with", "$key", prefix],
        ["content-length-range", 1, 64 * 1024 * 1024],
    ])
    policy = json.dumps({"expiration": expiry, "conditions": conditions}, separators=(",", ":"))
    encoded = base64.b64encode(policy.encode("utf-8"))
    fields["policy"] = encoded.decode("ascii")
    fields["x-goog-signature"] = sign(encoded).hex()
    return {"version": 1, "bucket": bucket, "prefix": prefix, "expiresAt": expiry, "fields": fields}
