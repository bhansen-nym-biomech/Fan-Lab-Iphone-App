"""Create a private simulator pairing file; print only the service-side digest."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import secrets
from urllib.parse import urlsplit


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("origin", help="Pinned HTTPS origin of the competition service")
    parser.add_argument("output", type=Path, help="A new private file outside your checkout")
    args = parser.parse_args()
    url = urlsplit(args.origin)
    if url.scheme != "https" or not url.hostname or url.username or url.password or url.path not in ("", "/") or url.query or url.fragment:
        parser.error("Use an HTTPS origin without a path or credentials")
    args.output.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    token = secrets.token_urlsafe(24)
    try:
        fd = os.open(args.output, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    except FileExistsError:
        parser.error("The pairing file already exists. Choose a new path to rotate the room code.")
    with os.fdopen(fd, "w", encoding="utf-8") as file:
        json.dump({"origin": args.origin.rstrip("/"), "code": token}, file)
    print(hashlib.sha256(token.encode()).hexdigest())


if __name__ == "__main__":
    main()
