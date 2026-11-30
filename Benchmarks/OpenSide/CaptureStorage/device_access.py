"""Issue or revoke camera backup access; uses the operator's signed-in gcloud."""

import argparse
from datetime import timedelta
import hashlib
import json
import os
from pathlib import Path
import secrets
import subprocess
from tempfile import TemporaryDirectory
from uuid import UUID, uuid4

from policy import signed_grant


def cloud(*args):
    subprocess.run([os.environ.get("GCLOUD", "gcloud"), *args, "--quiet"], check=True)


def write_private(path, value):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as out:
        json.dump(value, out, separators=(",", ":"))
        out.write("\n")


def registry_object(bucket, token):
    digest = hashlib.sha256(token.encode("ascii")).hexdigest()
    return f"gs://{bucket}/devices/{digest}.json"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    issue = commands.add_parser("issue", help="Make a short-lived upload form for offline pairing")
    issue.add_argument("--signer", required=True)
    issue.add_argument("--minutes", type=int, default=60)
    enroll = commands.add_parser("enroll", help="Register a new, individually revocable device token")
    enroll.add_argument("--registry", required=True)
    revoke = commands.add_parser("revoke", help="Disable future grant exchange for one enrollment")
    revoke.add_argument("--registry", required=True)
    revoke.add_argument("--enrollment", type=Path, required=True)
    for command in (issue, enroll):
        command.add_argument("--bucket", required=True)
        command.add_argument("--device-id", type=UUID, help="Reuse when renewing this device's prefix")
        command.add_argument("--output", type=Path, required=True, help="A new file outside the checkout")
    args = parser.parse_args()
    if args.action == "revoke":
        enrollment = json.loads(args.enrollment.read_text())
        if enrollment.get("version") != 2:
            parser.error("Supply the device's version 2 enrollment file")
        cloud("storage", "rm", registry_object(args.registry, enrollment["token"]))
        return

    device_id = str(args.device_id or uuid4())
    with TemporaryDirectory() as staging:
        temporary = Path(staging)
        if args.action == "issue":
            def sign(data):
                source = temporary / "policy"
                signature = temporary / "signature"
                source.write_bytes(data)
                cloud("iam", "service-accounts", "sign-blob", str(source), str(signature),
                      "--iam-account", args.signer)
                return signature.read_bytes()

            result = signed_grant(args.bucket, args.signer, device_id, sign, timedelta(minutes=args.minutes))
            write_private(args.output, result)
        else:
            token = secrets.token_urlsafe(32)
            result = {"version": 2, "bucket": args.bucket, "prefix": f"captures/{device_id}/", "token": token}
            write_private(args.output, result)
            record = temporary / "record.json"
            record.write_text(json.dumps({"active": True, "deviceID": device_id}))
            try:
                cloud("storage", "cp", str(record), registry_object(args.registry, token),
                      "--content-type=application/json", "--if-generation-match=0")
            except Exception:
                # Preserve the token to permit revocation if the server committed before a timeout.
                print("Registration could not be confirmed. Keep the private file and verify the registry record.")
                raise
    print(f"Device {device_id}. Private pairing file written to {args.output}.")


if __name__ == "__main__":
    main()
