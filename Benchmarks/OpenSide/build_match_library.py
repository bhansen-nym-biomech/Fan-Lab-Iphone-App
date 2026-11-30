"""Package a verified mobile roster using the reconstruction handoff and gallery tools."""
import argparse
import hashlib
import importlib
import json
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
from tempfile import TemporaryDirectory

import numpy as np


def sha(data):
    return hashlib.sha256(data).hexdigest()


def require(value, message):
    if not value:
        raise ValueError(message)


def build(cohort, package, board, tools, roster_module, timing_module, output, image_tool):
    schema = json.loads((package / "Redshift/Model/schema.json").read_bytes())
    checkpoint = schema["checkpoint"]
    namespace = "grouped2048:" + checkpoint["source_checkpoint_sha256"]
    proof = json.loads((cohort / "ranking.json").read_bytes())
    source = proof["source"]
    require(source["namespace"] == namespace, "The gallery belongs to a different encoder")
    require(sha((cohort / "deck-gallery.sqlite").read_bytes()) == source["databaseSha256"], "Unverified gallery")
    require(json.loads((cohort / "candidate-bundle/schema.json").read_bytes())["checkpoint"] == checkpoint,
            "Mobile and gallery checkpoint metadata differ")
    sys.path.insert(0, str(cohort / "candidate-bundle"))
    from preprocess import restore_bat, restore_original_side, unpack
    sys.path.insert(0, str(tools))
    peak_bat_time = importlib.import_module(timing_module).peak_bat_time
    eligible_references = importlib.import_module(roster_module).eligible_references

    media = json.loads((board / "assets/motions.json").read_bytes())["motions"]
    write_rows = []
    with sqlite3.connect((cohort / "deck-gallery.sqlite").as_uri() + "?mode=ro", uri=True) as db:
        roster = eligible_references(db, namespace)
    require(len(roster) == source["eligibleReferences"], "Roster count differs from published ranking")
    require(len({row[2]["player_id"] for row in roster}) == source["distinctHitters"], "Mets identity count differs")
    output.parent.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(dir=output.parent) as temp:
        stage = Path(temp)
        subprocess.run([image_tool, "-background", "none", str(board / "assets/team-121.svg"),
                        "-resize", "160x160", "-strip", str(stage / "mets.png")], check=True)
        for sid, side, meta, raw_vector, inf_sha, _ in roster:
            pose_file = cohort / "reference-inference" / (sid + ".npz")
            require(inf_sha == sha(pose_file.read_bytes()) == proof["references"][sid]["candidateInference"],
                    "Unverified motion " + sid)
            with np.load(pose_file) as data:
                time = data["time"]
                native = unpack(data["prediction"])
                emb = data["embedding"].astype("<f4")
            require(emb.tobytes() == raw_vector and sha(raw_vector) == proof["references"][sid]["embedding"],
                    "Gallery and reference vectors differ: " + sid)
            require(np.allclose(time, np.arange(len(time))/240., atol=1e-6, rtol=0),
                    "Reference isn't sampled at 240 Hz")
            body, bases = restore_original_side(native["positions_body_units"], native["basis_coefficients"],
                                                side, schema["output"]["opposite_indices"])
            bat = restore_bat(native["bat_positions_body_units"], side)
            peak = peak_bat_time(time, np.concatenate((body, bat), axis=1), meta["windows"]["active"])
            payload = b"".join(np.ascontiguousarray(a, dtype="<f4").tobytes() for a in (emb, body, bases, bat))
            data_name = sid + ".f32"
            (stage / data_name).write_bytes(payload)
            require(media[sid]["name"] == meta["name"] and media[sid]["side"] == side,
                    "Portrait identity differs: " + sid)
            original = board / media[sid]["portrait"]
            portrait = original.name
            shutil.copyfile(original, stage / portrait)
            write_rows.append({"id": sid, "playerID": meta["player_id"], "name": meta["name"], "side": side,
                               "frames": len(time), "peakTime": peak, "motionFile": data_name,
                               "motionSHA256": sha(payload), "portrait": portrait})
        catalog = {"version": 1, "scope": source["scope"], "rosterSnapshot": source["rosterSnapshot"],
                   "checkpointSHA256": checkpoint["source_checkpoint_sha256"],
                   "checkpointStep": checkpoint["source_checkpoint_step"], "dimension": 2048,
                   "gallerySHA256": source["databaseSha256"], "teamLogo": "mets.png", "players": write_rows}
        (stage / "library.json").write_text(json.dumps(catalog, indent=2, ensure_ascii=False) + "\n")
        artifacts = sorted(stage.iterdir())
        (stage / "SHA256SUMS").write_text("".join(f"{sha(f.read_bytes())}  {f.name}\n" for f in artifacts))
        output.mkdir(exist_ok=True)
        for item in stage.iterdir():
            if item.name != "library.json":
                item.replace(output / item.name)
        (stage / "library.json").replace(output / "library.json")
    print(f"{len(write_rows)} side-specific references for {source['distinctHitters']} Mets, update {checkpoint['source_checkpoint_step']}.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cohort", type=Path, required=True, help="Verified gallery and decoded reference outputs")
    parser.add_argument("--package-root", type=Path, required=True, help="Extracted AppleHitting handoff")
    parser.add_argument("--scoreboard", type=Path, required=True, help="Directory containing the roster imagery and assets/motions.json")
    parser.add_argument("--gallery-tools", type=Path, required=True, help="Directory containing the private gallery's Python modules")
    parser.add_argument("--roster-module", required=True, help="Gallery module that provides eligible_references")
    parser.add_argument("--timing-module", required=True, help="Gallery module that provides peak_bat_time")
    parser.add_argument("--output", type=Path, default=Path(__file__).parent / "Assets/MatchLibrary")
    parser.add_argument("--magick", default=shutil.which("magick") or "/opt/homebrew/bin/magick")
    args = parser.parse_args()
    build(args.cohort.resolve(), args.package_root.resolve(), args.scoreboard.resolve(),
          args.gallery_tools.resolve(), args.roster_module, args.timing_module, args.output, args.magick)
