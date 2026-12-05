"""Print the global leaderboard allowlist for a released Mets Match library."""

from hashlib import sha256
import json
from pathlib import Path
import sys


def board_id(player_id, version):
    value = f"global-v2/{len(version.encode())}:{version}{len(player_id.encode())}:{player_id}"
    return sha256(value.encode()).hexdigest()


def roster_boards(manifest):
    version = "whole-cosine-v1/" + sha256(manifest).hexdigest()
    players = json.loads(manifest)["players"]
    return {row["playerID"]: board_id(row["playerID"], version) for row in players}


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: python3 roster_boards.py /path/to/MatchLibrary/library.json")
    print(";".join(sorted(roster_boards(Path(sys.argv[1]).read_bytes()).values())))
