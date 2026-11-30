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

from tracking_variants import HITTER_LOCATOR_STRIDES

MODELS = ("hitter", "body", "bat", "redshift")
CLOCK = "sample_playback_end_to_reconstruction_seconds"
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
    provenance = row["buildProvenance"]
    locator_stride = provenance.get("hitterLocatorStride", 1)
    if type(locator_stride) is not int or locator_stride not in HITTER_LOCATOR_STRIDES:
        raise ValueError(f"Unsupported hitter locator stride {locator_stride}")
    bat_width = provenance.get("batBatchSize", 1)
    if type(bat_width) is not int or bat_width not in (1, 4):
        raise ValueError(f"Unsupported bat batch size {bat_width}")
    if bat_width > 1 and provenance.get("concurrentTracking") is not False:
        raise ValueError("The bat batching experiment requires serial hitter and body processing")
    for stage in MODELS:
        key = stage + "_inference_calls"
        calls = number(metrics, key)
        if (calls != int(calls) or (stage == "hitter" and not math.ceil(frames / locator_stride) <= calls <= frames)
                or (stage == "bat" and calls != math.ceil(frames / bat_width))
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
    if locator_stride > 1:
        if (provenance.get("concurrentTracking") is not False or bat_width != 1
                or provenance.get("hitterHeldBoxPaddingFraction") != 0.05):
            raise ValueError("Buffered hitter localization requires serial tracking and the verified held-box padding")
        keys = ("hitter_box_held_frames", "hitter_box_missing_frames", "hitter_locator_reacquisition_calls")
        held, missing, retries = (number(metrics, key) for key in keys)
        calls = result["hitter_inference_calls"]
        allowed_holds = (calls - missing) * (locator_stride - 1)
        if (any(v != int(v) for v in (held, missing, retries))
                or calls + held != frames or missing > calls
                or result["body_inference_calls"] + missing != frames
                or not 0 <= allowed_holds - held < locator_stride
                or not 0 <= missing - retries <= 1
                or (missing > retries and held != allowed_holds)):
            raise ValueError("Locator calls, held crops, missing boxes and reacquisition attempts contradict the schedule")
        result.update(zip(keys, (held, missing, retries)))
    bat_frames = result["bat_inference_calls"]
    if bat_width > 1 or "bat_inference_frames" in metrics:
        bat_frames = number(metrics, "bat_inference_frames")
    if bat_frames != frames:
        raise ValueError("Bat predictions did not cover every accepted source frame")
    if bat_width > 1:
        full = number(metrics, "bat_full_batch_calls")
        last = number(metrics, "bat_last_batch_size")
        complete_batches, tail = divmod(int(frames), bat_width)
        if full != complete_batches or last != (tail or bat_width):
            raise ValueError("Full bat batch count or final batch length differs from the source sequence")
        result["bat_full_batch_calls"] = full
        result["bat_last_batch_size"] = last
    result["bat_inference_frames"] = bat_frames
    result["bat_inference_ms_per_source_frame"] = 1000 * result["bat_inference_seconds"] / bat_frames
    if "bat_hitter_body_overlap_seconds" in metrics or provenance.get("concurrentTracking") is not None:
        result["bat_hitter_body_overlap_seconds"] = number(metrics, "bat_hitter_body_overlap_seconds")
    elif (str(row["appBuild"]) == "16" and provenance.get("benchmarkSourceSHA256", {}).get("Benchmark/BenchmarkPipeline.swift")
          == "602c1f38f182fceb17fd9728dd773aec765a37fac492616fcfa3aa6964e91910"):
        # The original build 16 control ran the bat and hitter/body branches serially.
        result["bat_hitter_body_overlap_seconds"] = 0.0
    if provenance.get("concurrentTracking") is False and result["bat_hitter_body_overlap_seconds"] != 0:
        raise ValueError("Serial run reports overlapping bat and hitter/body stages")
    if "bat_hitter_body_overlap_seconds" in result:
        wall_parts(result)
    return result


def wall_parts(values):
    overlap = values["bat_hitter_body_overlap_seconds"]
    parts = {
        "hitterBody": values["hitter_processing_seconds"] + values["body_processing_seconds"] - overlap,
        "bat": values["bat_processing_seconds"] - overlap,
        "overlap": overlap,
        "redshift": values["redshift_processing_seconds"],
    }
    parts["other"] = values[CLOCK] - sum(parts.values())
    if min(parts.values()) < 0:
        raise ValueError("Measured stage intervals or overlap exceed their wall-clock boundaries")
    return parts


def median_wall_stack(runs):
    # Tie-break equal durations reproducibly. For an even count, the midpoint of each
    # component in the central pair adds up to the conventional median elapsed time.
    ordered = sorted(runs, key=lambda pair: (pair[1][CLOCK], pair[0]["runID"]))
    center = ordered[(len(runs) - 1) // 2:len(runs) // 2 + 1]
    if any("bat_hitter_body_overlap_seconds" not in values for _, values in center):
        return None
    parts = [wall_parts(values) for _, values in center]
    return {"runIDs": [run["runID"] for run, _ in center],
            "seconds": {key: sum(row[key] for row in parts) / len(parts) for key in parts[0]}}


def cohort(row):
    columns = ("appVersion", "appBuild", "bundleID", "hardwareIdentifier", "os", "packageRelease",
               "sampleID", "sampleVideoSHA256", "frameCount", "outputPoses", "warmth", "lowPowerMode")
    identity = {key: row[key] for key in columns}
    config = json.dumps(row["buildProvenance"], sort_keys=True, separators=(",", ":"))
    identity["buildConfigSHA256"] = hashlib.sha256(config.encode()).hexdigest()
    identity["batHead"] = row["buildProvenance"].get("batHead")
    identity["concurrentTracking"] = row["buildProvenance"].get("concurrentTracking")
    identity["batBatchSize"] = row["buildProvenance"].get("batBatchSize", 1)
    identity["hitterLocatorStride"] = row["buildProvenance"].get("hitterLocatorStride", 1)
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
        results.append({"cohort": json.loads(group), "n": len(runs), "medianWallStack": median_wall_stack(runs),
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
