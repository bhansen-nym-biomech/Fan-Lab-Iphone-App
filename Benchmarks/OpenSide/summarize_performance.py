#!/usr/bin/env python3
"""Summarize versioned, physical-device Film Room timing receipts as JSON."""

import argparse
from collections import defaultdict
import hashlib
import json
import math
from pathlib import Path
from statistics import median
from uuid import UUID


MODELS = ("hitter", "body", "bat", "redshift")
CLIP_TIMINGS = (
    "sample_playback_end_to_reconstruction_seconds",
    "clip_to_reconstruction_seconds", "input_to_reconstruction_seconds",
    "detector_constructor_load_seconds", "decode_and_track_seconds", "tracking_seconds",
    "reader_next_buffer_seconds", "upright_render_seconds",
    "finish_including_redshift_load_seconds", "grid_resample_seconds",
    "redshift_model_load_seconds", "bat_length_constraint_seconds",
)


def receipt_paths(inputs):
    for path in inputs:
        if not path.is_dir():
            yield path
            continue
        for entry in sorted(path.rglob("*.json")):
            if entry.name not in {"latest.json", "last-success.json"}:
                try:
                    UUID(entry.stem)
                except ValueError:
                    continue
            yield entry


def summarize(values):
    return {"median": median(values), "min": min(values), "max": max(values)}


def number(mapping, key):
    value = mapping.get(key)
    if type(value) not in (int, float) or not math.isfinite(value) or value < 0:
        raise ValueError(f"Missing or invalid {key}")
    return value


def measurements(row):
    if row.get("platform") != "physical iOS device" or row.get("mode") != "saved-video-postcapture-proxy":
        raise ValueError("Not a physical-device saved-video run")
    if row.get("foregroundThroughout") is not True or row.get("error"):
        raise ValueError(row.get("error") or "Run was backgrounded")
    metrics = row["metrics"]
    if metrics.get("inference_profile_version") != 1:
        raise ValueError("Missing or unsupported inference profile")
    frames = number(row, "frameCount")
    if frames < 2 or frames != int(frames) or frames != number(metrics, "source_expected_display_frames"):
        raise ValueError("Incomplete Film Room input")
    if number(row, "outputPoses") < 2 or number(row, "embeddingValues") != 2048:
        raise ValueError("Incomplete reconstruction")
    if not row.get("motionSHA256") or not row.get("sampleVideoSHA256"):
        raise ValueError("Missing motion or clip identity")
    result = {key: number(metrics, key) for key in CLIP_TIMINGS}
    result["tracking_ms_per_source_frame"] = 1000 * result["tracking_seconds"] / frames
    for stage in MODELS:
        key = stage + "_inference_calls"
        calls = number(metrics, key)
        if (calls != int(calls) or (stage in {"hitter", "bat"} and calls != frames)
                or (stage == "body" and calls > frames) or (stage == "redshift" and calls != 1)):
            raise ValueError(f"Inconsistent {key} ({calls} calls, {frames} frames)")
        result[key] = calls
        infer_key = stage + "_inference_seconds"
        result[infer_key] = number(metrics, infer_key)
        processing_key = stage + "_processing_seconds"
        result[processing_key] = number(metrics, processing_key)
        if calls:
            result[stage + "_inference_ms_per_call"] = 1000 * result[infer_key] / calls
            result[stage + "_inference_p50_ms"] = number(metrics, stage + "_inference_p50_ms")
            result[stage + "_inference_p95_ms"] = number(metrics, stage + "_inference_p95_ms")
    result["all_model_inference_seconds"] = sum(result[stage + "_inference_seconds"] for stage in MODELS)
    return result


def cohort(row):
    columns = ("appVersion", "appBuild", "bundleID", "hardwareIdentifier", "os", "packageRelease",
               "sampleID", "sampleVideoSHA256", "frameCount", "outputPoses", "warmth", "lowPowerMode")
    identity = {key: row[key] for key in columns}
    config = json.dumps(row["buildProvenance"], sort_keys=True, separators=(",", ":"))
    identity["buildConfigSHA256"] = hashlib.sha256(config.encode()).hexdigest()
    return identity


def collect(inputs):
    rejected = []
    seen = {}
    conflicts = set()
    for path in receipt_paths(inputs):
        try:
            row = json.loads(path.read_text())
            if not isinstance(row, dict):
                raise ValueError("Expected a receipt object")
            run_id = str(UUID(row["runID"]))
            if run_id in conflicts:
                continue
            if run_id in seen:
                if row != seen[run_id][0]:
                    del seen[run_id]
                    conflicts.add(run_id)
                    raise ValueError(f"Conflicting receipt for run {run_id}")
                continue
            values = measurements(row)
            identity = cohort(row)
            audit = {key: row[key] for key in ("runID", "createdAt", "motionSHA256",
                                                "thermalStateAtStart", "thermalStateAtEnd")}
        except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
            rejected.append({"file": str(path), "reason": str(error)})
            continue
        seen[run_id] = (row, identity, audit, values)
    groups = defaultdict(list)
    for _, identity, audit, values in seen.values():
        groups[json.dumps(identity, sort_keys=True)].append((audit, values))
    results = []
    for group, runs in sorted(groups.items()):
        numbers = defaultdict(list)
        for _, values in runs:
            for key, value in values.items():
                numbers[key].append(value)
        results.append({"cohort": json.loads(group), "n": len(runs),
                        "timings": {key: summarize(values) for key, values in numbers.items()},
                        "runs": sorted((run for run, _ in runs), key=lambda run: run["createdAt"])})
    return {"includedRuns": len(seen), "groups": results, "excluded": rejected}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("receipts", nargs="+", type=Path, help="Receipt files or copied OpenSide directories")
    args = parser.parse_args()
    report = collect(args.receipts)
    print(json.dumps(report, indent=2))
    return 0 if report["includedRuns"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
