"""Compare verified 2D observations and reconstructed motion from the four iPhone bat experiments."""
import argparse
from collections import defaultdict
from datetime import datetime
import hashlib
import json
import math
from pathlib import Path
import tempfile
from uuid import UUID

from append_performance_step import FIRST, REPEAT, SUITE
from bat_endpoint_model import ENDPOINT_FILES, REBUILD_FILES, expected_receipt


CATALOG = {digest: (title, frames) for _, title, digest, frames in SUITE}
BUILDS = {
    17: ("rectangle-tip-knob", False),
    18: ("tip-knob", False),
    19: ("rectangle-tip-knob", True),
    20: ("tip-knob", True),
}
POINTS = ("joints", "tip", "knob")
MOTION = ("time_seconds", "positions", "bases", "bat_positions", "embedding")


def finite(value):
    return type(value) in (int, float) and math.isfinite(value)


def load_receipts(root, build, reference_ids=None):
    clips = defaultdict(list)
    directory = root / f"build-{build}"
    identities = set()
    configurations = set()
    sample_ids = {}
    for path in sorted((directory / "receipts").glob("*.json")):
        row = json.loads(path.read_bytes())
        run, clip, digest = row["runID"], row["sampleID"], row["sampleVideoSHA256"]
        identity = UUID(run)
        if (identity in identities or path.stem != run or digest not in CATALOG
                or not isinstance(clip, str) or not clip or str(row["appBuild"]) != str(build)):
            raise ValueError(f"{path}: wrong run ID, input or build")
        identities.add(identity)
        if sample_ids.setdefault(digest, clip) != clip:
            raise ValueError(f"{path}: conflicting sample IDs for one video SHA-256")
        _, frames = CATALOG[digest]
        provenance = row["buildProvenance"]
        if (provenance["batHead"], provenance["concurrentTracking"]) != BUILDS[build]:
            raise ValueError(f"{path}: different bat model or scheduling configuration")
        endpoint = provenance.get("endpointModel")
        if BUILDS[build][0] == "tip-knob":
            if endpoint not in (expected_receipt(ENDPOINT_FILES), expected_receipt(REBUILD_FILES)):
                raise ValueError(f"{path}: unknown endpoint model package identity")
        elif endpoint is not None:
            raise ValueError(f"{path}: stock control includes an endpoint model")
        configurations.add(json.dumps(provenance, sort_keys=True))
        if row["frameCount"] != frames or row["outputPoses"] < 2 or row["embeddingValues"] != 2048:
            raise ValueError(f"{path}: input identity or frame/pose/embedding counts failed")
        if (row["platform"] != "physical iOS device" or row["mode"] != "saved-video-postcapture-proxy"
                or row["foregroundThroughout"] is not True or row["visibleMeasurementValid"] is not True
                or row.get("error")):
            raise ValueError(f"{path}: invalid physical Film Room run")
        clips[clip].append(row)
    if len(configurations) > 1:
        raise ValueError(f"Build {build}: receipt configurations differ")
    if set(sample_ids) != set(CATALOG) or len(set(sample_ids.values())) != len(CATALOG):
        raise ValueError(f"Build {build}: need all three catalog clips with unique sample identities")
    if reference_ids is not None and sample_ids != reference_ids:
        raise ValueError(f"Build {build}: sample identities differ from build 17")
    for clip in sample_ids.values():
        rows = clips[clip]
        # UUID and copy order cannot establish a repeat's position within the session.
        rows.sort(key=lambda row: datetime.fromisoformat(row["createdAt"].replace("Z", "+00:00")))
        if (len(rows) != 4 or [row["warmth"] for row in rows] != [FIRST, REPEAT, REPEAT, REPEAT]
                or len({row["createdAt"] for row in rows}) != 4):
            raise ValueError(f"Build {build}, {clip}: need one first and three chronologically ordered repeats")
    return clips


def read_audits(root, row):
    directory = root / ("build-" + str(row["appBuild"])) / "audits"
    decoded = {}
    for role, key in (("tracking", "trackingAuditSHA256"), ("motion", "canonicalMotionSHA256")):
        path = directory / (row["runID"] + f".{role}.json")
        blob = path.read_bytes()
        if hashlib.sha256(blob).hexdigest() != row[key]:
            raise ValueError(f"{path}: SHA-256 differs from receipt")
        decoded[role] = json.loads(blob)
    frames, motion = decoded["tracking"], decoded["motion"]
    if not isinstance(frames, list) or len(frames) != row["frameCount"]:
        raise ValueError(f"{row['runID']}: source frame count differs")
    previous = -math.inf
    for frame in frames:
        if set(frame) - {"pts", "joints", "tip", "knob"}:
            raise ValueError(f"{row['runID']}: unrecognized tracking audit fields")
        if (not finite(frame["pts"]) or frame["pts"] <= previous
                or not isinstance(frame["joints"], list) or len(frame["joints"]) != 12):
            raise ValueError(f"{row['runID']}: invalid frame timestamp or joint count")
        previous = frame["pts"]
        for point in [*frame["joints"], frame.get("tip"), frame.get("knob")]:
            if point is not None and (not isinstance(point, list) or len(point) != 2 or not all(map(finite, point))):
                raise ValueError(f"{row['runID']}: invalid normalized point")
    poses = row["outputPoses"]
    lengths = (poses, poses * 78, poses * 234, poses * 6, 2048)
    if set(motion) != set(MOTION):
        raise ValueError(f"{row['runID']}: unrecognized motion audit keys")
    for key, length in zip(MOTION, lengths):
        values = motion[key]
        if not isinstance(values, list) or len(values) != length or not all(map(finite, values)):
            raise ValueError(f"{row['runID']}: invalid {key} shape or non-finite value")
    if any(abs(b - a - 1 / 240) >= 1e-6 for a, b in zip(motion["time_seconds"], motion["time_seconds"][1:])):
        raise ValueError(f"{row['runID']}: invalid motion grid")
    return decoded


def numeric_stats(left, right):
    if len(left) != len(right):
        raise ValueError("Paired arrays have different lengths")
    different = 0
    maximum = 0.0
    if left != right:
        for a, b in zip(left, right):
            if a != b:
                different += 1
                maximum = max(maximum, abs(a - b))
    return {"comparedScalars": len(left), "differentScalars": different, "maxAbsDelta": maximum}


def point_stats(left, right):
    if len(left) != len(right):
        raise ValueError("Paired 2D point arrays have different lengths")
    left_values, right_values = [], []
    reference_only = candidate_only = both_missing = 0
    for a, b in zip(left, right):
        if a is None and b is None:
            both_missing += 1
        elif b is None:
            reference_only += 1
        elif a is None:
            candidate_only += 1
        else:
            left_values.extend(a)
            right_values.extend(b)
    return {**numeric_stats(left_values, right_values), "referenceOnly": reference_only,
            "candidateOnly": candidate_only, "bothMissing": both_missing,
            "maskDifferences": reference_only + candidate_only}


def compare_pair(left, right, reference, candidate):
    a, b = left["tracking"], right["tracking"]
    fields = {"pts": numeric_stats([f["pts"] for f in a], [f["pts"] for f in b])}
    for key in POINTS:
        def points(frames):
            if key == "joints":
                return [p for f in frames for p in f["joints"]]
            return [f.get(key) for f in frames]
        fields[key] = point_stats(points(a), points(b))
    for key in MOTION:
        fields[key] = numeric_stats(left["motion"][key], right["motion"][key])
    return {
        "referenceRunID": reference["runID"], "candidateRunID": candidate["runID"], "warmth": candidate["warmth"],
        "exactTracking": all(fields[key]["differentScalars"] == 0 and fields[key].get("maskDifferences", 0) == 0
                             for key in ("pts", *POINTS)),
        "exactMotion": all(fields[key]["differentScalars"] == 0 for key in MOTION),
        "identicalTrackingBytes": reference["trackingAuditSHA256"] == candidate["trackingAuditSHA256"],
        "identicalMotionBytes": reference["canonicalMotionSHA256"] == candidate["canonicalMotionSHA256"],
        "fields": fields,
    }


def summarize(pairs):
    fields = {}
    for key, stats in pairs[0]["fields"].items():
        fields[key] = {}
        for metric in stats:
            reduce = max if metric == "maxAbsDelta" else sum
            fields[key][metric] = reduce(p["fields"][key][metric] for p in pairs)
    return {"pairs": len(pairs), "exactTrackingRuns": sum(p["exactTracking"] for p in pairs),
            "exactMotionRuns": sum(p["exactMotion"] for p in pairs),
            "byteIdenticalTrackingRuns": sum(p["identicalTrackingBytes"] for p in pairs),
            "byteIdenticalMotionRuns": sum(p["identicalMotionBytes"] for p in pairs), "fields": fields}


def compare(root):
    baseline = load_receipts(root, 17)
    reference_ids = {runs[0]["sampleVideoSHA256"]: clip for clip, runs in baseline.items()}
    receipts = {17: baseline}
    receipts.update({build: load_receipts(root, build, reference_ids) for build in BUILDS if build != 17})
    settings = {(r["hardwareIdentifier"], r["os"], r["packageManifestSHA256"], r["lowPowerMode"],
                 r["buildProvenance"]["sampleManifestSHA256"], r["buildProvenance"]["redshiftComputeUnits"])
                for clips in receipts.values() for rows in clips.values() for r in rows}
    if len(settings) != 1:
        raise ValueError("Device, software, power mode, source manifest or Redshift compute configuration changed")
    endpoint_packages = {row["buildProvenance"]["endpointModel"]["candidatePackageTreeSHA256"]
                         for b in (18, 20) for rows in receipts[b].values() for row in rows}
    if len(endpoint_packages) != 1:
        raise ValueError("The endpoint package changed between serial and concurrent tests")
    all_ids = [r["runID"] for clips in receipts.values() for rows in clips.values() for r in rows]
    if len(set(all_ids)) != len(all_ids):
        raise ValueError("Reused run ID across builds")
    builds = {str(b): {"batHead": head, "concurrentTracking": concurrent, "clips": {}} for b, (head, concurrent) in BUILDS.items()}
    for clip in baseline:
        references = receipts[17][clip]
        controls = [read_audits(root, row) for row in references]
        for build in BUILDS:
            pairs = []
            for index, candidate in enumerate(receipts[build][clip]):
                if build == 17 and index == 0:
                    continue
                ref_index = 0 if build == 17 else index
                right = controls[index] if build == 17 else read_audits(root, candidate)
                pairs.append(compare_pair(controls[ref_index], right, references[ref_index], candidate))
            builds[str(build)]["clips"][clip] = {**summarize(pairs), "comparisons": pairs}
    for build in builds.values():
        build["summary"] = summarize([p for c in build["clips"].values() for p in c["comparisons"]])
    return {"referenceBuild": 17, "builds": builds,
            "pairing": "Build 17 repeats vs first. Other builds vs build 17 by clip, first/repeat and completion order.",
            "pointUnits": "normalized upright source-image coordinates", "comparison": "exact decoded scalar equality and validity masks"}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("evidence_root", type=Path)
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    result = json.dumps(compare(args.evidence_root), indent=2, allow_nan=False) + "\n"
    if args.output:
        with tempfile.NamedTemporaryFile(mode="w", dir=args.output.parent, delete=False) as out:
            out.write(result)
        Path(out.name).replace(args.output)
    else:
        print(result, end="")
