"""Register a simulator-only app identity and write its private installation seed on the Mac."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import tempfile
from uuid import uuid4

def write_secret(path, content):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(content, f)

if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--registry", required=True); p.add_argument("--output", type=Path, required=True)
    p.add_argument("--origin", default="http://127.0.0.1:18743")
    args = p.parse_args()
    token = secrets.token_urlsafe(32)
    device = str(uuid4())
    write_secret(args.output, {"token":token,"origin":args.origin,"deviceID":device})
    path = "gs://" + args.registry + "/sync-v2/tokens/" + hashlib.sha256(token.encode()).hexdigest() + ".json"
    with tempfile.NamedTemporaryFile(mode="w") as f:
        json.dump({"active":True, "deviceID":device, "enrollment":"simulator"}, f); f.flush()
        subprocess.run([os.environ.get("GCLOUD","gcloud"),"storage","cp",f.name,path,
                        "--content-type=application/json","--if-generation-match=0","--quiet"],
                        check=True, stdout=subprocess.DEVNULL)
    print("Simulator identity provisioned:", device)
