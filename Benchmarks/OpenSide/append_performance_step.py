#!/usr/bin/env python3
"""Append one measured iPhone optimization step to the standalone HTML report."""

import argparse
from collections import defaultdict
from datetime import date, datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import tempfile

from summarize_performance import collect, CLOCK, MODELS


FIRST = "first-prediction"
REPEAT = "reused-detectors-after-completed-swing"
THERMAL = ("nominal", "fair", "serious", "critical")
SUITE = (
    ("bruin", "Bruin", "48d889869175eb6bc78b1d5f1efa1ff61351be8a0ed89550e3a862fefd709d29", 150),
    ("scout-bp-006", "Scout BP 006", "34e4e2a85e7ee28eba74c345dbe5035b7d2bd4dfda8c9d1ad57a7db5fe2856ea", 81),
    ("lab-swing", "Lab swing", "e039911677629ddf3c51f48e9e60b6e5010908ab099d727d8947869ed9cbe2a5", 120),
)
DATA_BLOCK = re.compile(
    r"""<script\b(?=[^>]*\sid=["']performance-data["'])(?=[^>]*\stype=["']application/json["'])[^>]*>(.*?)</script\s*>""",
    re.IGNORECASE | re.DOTALL,
)


def thermal_states(groups):
    codes = {run[key] for group in groups for run in group["runs"]
             for key in ("thermalStateAtStart", "thermalStateAtEnd")}
    if any(type(code) != int or code not in range(len(THERMAL)) for code in codes):
        raise ValueError("Unrecognized iPhone thermal state in the timing receipts.")
    return [THERMAL[code] for code in sorted(codes)]


def clip_entry(clip, groups, partial):
    first, repeat = groups.get(FIRST), groups.get(REPEAT)
    if repeat is None or (not partial and (first is None or repeat["n"] < 3)):
        raise ValueError(f"{clip['name']} needs a first run and three repeats for a full entry, "
                         "or at least one repeat with --partial.")
    cohort, timings = repeat["cohort"], repeat["timings"]
    if cohort["frameCount"] != clip["frames"]:
        raise ValueError(f"Source frame count differs from the baseline for {clip['name']}.")
    if first and any(first["cohort"][key] != cohort[key] for key in ("sampleID", "frameCount", "outputPoses")):
        raise ValueError(f"First and repeat results describe different trials for {clip['name']}.")
    stages = {}
    for model in MODELS:
        def stage_median(metric):
            entry = timings.get(model + "_" + metric)
            return entry["median"] if entry else None
        stages[model] = {
            "calls": stage_median("inference_calls"),
            "msPerCall": stage_median("inference_ms_per_call"),
            "p95Ms": stage_median("inference_p95_ms"),
            "inferenceSeconds": stage_median("inference_seconds"),
            "processingSeconds": stage_median("processing_seconds"),
        }
        if model == "bat":
            stages[model].update(batchSize=cohort["batBatchSize"], frames=stage_median("inference_frames"),
                                 msPerFrame=stage_median("inference_ms_per_source_frame"),
                                 fullBatchCalls=stage_median("full_batch_calls"), lastBatchSize=stage_median("last_batch_size"))
        if model == "hitter" and cohort["hitterLocatorStride"] > 1:
            stages[model].update(locatorStride=cohort["hitterLocatorStride"],
                                 heldFrames=stage_median("box_held_frames"), missingFrames=stage_median("box_missing_frames"),
                                 reacquisitionCalls=stage_median("locator_reacquisition_calls"))
    return {**clip, "poses": cohort["outputPoses"], "first": first["timings"][CLOCK]["median"] if first else None,
            "repeat": timings[CLOCK], "firstRuns": first["n"] if first else 0, "repeatRuns": repeat["n"],
            "thermal": thermal_states(groups.values()), "repeatThermal": thermal_states([repeat]), "stages": stages,
            "wallStacks": {"first": first["medianWallStack"] if first else None, "repeat": repeat["medianWallStack"]}}


def attach_output_comparison(clip, groups, result, build):
    sample_id = groups[REPEAT]["cohort"]["sampleID"]
    audit = result["builds"][build]["clips"][sample_id]
    same_build = str(result["referenceBuild"]) == build
    compared_ids = {row["candidateRunID"].lower() for row in audit["comparisons"]}
    if same_build:
        compared_ids.update(row["referenceRunID"].lower() for row in audit["comparisons"])
    timing_ids = {row["runID"].lower() for group in groups.values() for row in group["runs"]}
    if compared_ids != timing_ids or len(audit["comparisons"]) != audit["pairs"]:
        raise ValueError(f"Output comparisons do not cover the timing receipts for {clip['name']}.")
    clip["outputComparison"] = {key: audit[key] for key in ("pairs", "exactTrackingRuns", "exactMotionRuns", "fields")}
    clip["outputComparison"]["reference"] = (
        "Repeats compared with the first prediction in build " + build if same_build else
        "Matched by clip, detector reuse and repeat order against build " + str(result["referenceBuild"])
    )


def receipt_ids(groups):
    return {run["runID"].lower() for group in groups for run in group["runs"]}


def receipt_fingerprint(ids):
    return hashlib.sha256("\n".join(sorted(ids)).encode()).hexdigest()


def closing_control(path, opening_groups, clips):
    control = collect([path])
    if control["excluded"]:
        raise ValueError("Invalid closing stock receipts: " + "; ".join(r["reason"] for r in control["excluded"]))
    by_cohort = {json.dumps(group["cohort"], sort_keys=True): group for group in control["groups"]}
    if set(by_cohort) != {json.dumps(group["cohort"], sort_keys=True) for group in opening_groups}:
        raise ValueError("Closing stock must match every opening cohort including exact build configuration, phone and clip.")
    fresh = receipt_ids(control["groups"])
    if fresh & receipt_ids(opening_groups):
        raise ValueError("Closing stock uses a run ID from the opening stock measurement.")
    def timestamps(groups):
        return [datetime.fromisoformat(run["createdAt"].replace("Z", "+00:00")) for g in groups for run in g["runs"]]
    times = timestamps(control["groups"])
    if min(times) <= max(timestamps(opening_groups)):
        raise ValueError("The closing stock session must follow the opening stock measurement.")
    by_clip = defaultdict(dict)
    for group in opening_groups:
        measured = by_cohort[json.dumps(group["cohort"], sort_keys=True)]
        warmth = group["cohort"]["warmth"]
        expected = 1 if warmth == FIRST else 3
        if group["n"] != expected or measured["n"] != expected:
            raise ValueError("Opening and closing stock require one first prediction and three repeats per clip.")
        by_clip[group["cohort"]["sampleVideoSHA256"]][warmth] = measured
    results = []
    for clip in clips:
        runs = by_clip[clip["hash"]]
        results.append({"hash": clip["hash"], "frames": clip["frames"], "poses": clip["poses"],
                        "first": runs[FIRST]["timings"][CLOCK]["median"], "repeat": runs[REPEAT]["timings"][CLOCK],
                        "firstRuns": runs[FIRST]["n"], "repeatRuns": runs[REPEAT]["n"],
                        "repeatThermal": thermal_states([runs[REPEAT]])})
    return {"receiptSetSHA256": receipt_fingerprint(fresh), "firstReceiptAt": min(times).isoformat(),
            "lastReceiptAt": max(times).isoformat(), "clips": results}


def measured_step(args, steps, summary):
    groups = summary["groups"]
    if summary["excluded"]:
        reasons = sorted({row["reason"] for row in summary["excluded"]})
        raise ValueError("Invalid receipts in this import: " + "; ".join(reasons))
    if not groups:
        raise ValueError("No valid profiled physical-phone receipts were found.")
    if not steps and args.partial:
        raise ValueError("The first entry establishes the full baseline. Run without --partial.")
    compare = ("appVersion", "appBuild", "bundleID", "hardwareIdentifier", "os", "lowPowerMode",
               "packageRelease", "buildConfigSHA256")
    first_cohort = groups[0]["cohort"]
    if any(group["cohort"][key] != first_cohort[key] for group in groups for key in compare):
        raise ValueError("Use receipts from a single build, package, phone model, OS and power setting.")
    by_hash = defaultdict(dict)
    for group in groups:
        cohort = group["cohort"]
        by_state = by_hash[cohort["sampleVideoSHA256"]]
        warmth = cohort["warmth"]
        if warmth not in (FIRST, REPEAT) or warmth in by_state:
            raise ValueError("Multiple or unsupported measurement cohorts for the same clip and reuse state.")
        by_state[warmth] = group
    template = (steps[0]["clips"] if steps else
                [dict(id=i, name=n, hash=h, frames=f) for i, n, h, f in SUITE])
    expected = {clip["hash"] for clip in template}
    if by_hash.keys() - expected:
        raise ValueError("Imported clip hash is outside the baseline suite.")
    if not args.partial and expected != by_hash.keys():
        raise ValueError("The full suite is incomplete. Use --partial to record a measured subset.")
    clips = [clip_entry({key: clip[key] for key in ("id", "name", "hash", "frames")},
                        by_hash[clip["hash"]], args.partial) for clip in template if clip["hash"] in by_hash]
    parity_by_clip = dict(args.clip_parity)
    if len(parity_by_clip) != len(args.clip_parity) or parity_by_clip.keys() - {c["id"] for c in clips}:
        raise ValueError("--clip-parity requires a unique measured clip ID for each comparison.")
    for clip in clips:
        if clip["id"] in parity_by_clip:
            clip["parity"] = parity_by_clip[clip["id"]]
    if args.output_comparison:
        comparisons = json.loads(args.output_comparison.read_text(encoding="utf-8"))
        for clip in clips:
            attach_output_comparison(clip, by_hash[clip["hash"]], comparisons, str(first_cohort["appBuild"]))
    fingerprint = receipt_fingerprint(receipt_ids(groups))
    if any(step.get("receiptSetSHA256") == fingerprint for step in steps):
        raise ValueError("These timing receipts were already recorded as a step.")
    step = {"id": "step-" + str(len(steps)) if steps else "baseline", "date": args.date,
            "title": args.title, "change": args.change, "revision": args.revision, "parity": args.parity,
            "conditions": args.conditions, "partial": args.partial, "clock": CLOCK, "profileVersion": 1,
            "experiment": args.experiment, "batHead": first_cohort["batHead"],
            "concurrentTracking": first_cohort["concurrentTracking"],
            "appVersion": first_cohort["appVersion"], "build": str(first_cohort["appBuild"]),
            "device": first_cohort["hardwareIdentifier"], "os": first_cohort["os"],
            "lowPowerMode": first_cohort["lowPowerMode"], "package": first_cohort["packageRelease"],
            "buildConfigSHA256": first_cohort["buildConfigSHA256"], "receiptSetSHA256": fingerprint, "clips": clips}
    if args.closing_control:
        if (not args.experiment or args.partial or step["batHead"] != "rectangle-tip-knob"
                or step["concurrentTracking"] is not False or any(s.get("experiment") == args.experiment for s in steps)):
            raise ValueError("--closing-control belongs on the full opening stock serial arm of a new experiment.")
        step["closingControl"] = closing_control(args.closing_control, groups, clips)
    return step


def append(args):
    summary = collect(args.receipts)
    report = args.report.resolve()
    # The directory stays stable when the report inode is atomically replaced.
    directory = os.open(report.parent, os.O_RDONLY)
    try:
        fcntl.flock(directory, fcntl.LOCK_EX)
        html = report.read_text(encoding="utf-8")
        blocks = list(DATA_BLOCK.finditer(html))
        if len(blocks) != 1:
            raise ValueError("Report must contain exactly one performance-data JSON script.")
        block = blocks[0]
        data = json.loads(block.group(1))
        if not isinstance(data, dict) or not isinstance(data.get("steps"), list):
            raise ValueError("Report JSON must contain a steps array.")
        step = measured_step(args, data["steps"], summary)
        data["steps"].append(step)
        encoded = json.dumps(data, ensure_ascii=False, indent=2, allow_nan=False).replace("<", r"\u003c")
        updated = html[:block.start(1)] + "\n" + encoded + "\n" + html[block.end(1):]
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=report.parent, delete=False) as tmp:
            temp_path = Path(tmp.name)
            try:
                tmp.write(updated)
                tmp.flush()
                os.fsync(tmp.fileno())
                temp_path.chmod(stat.S_IMODE(report.stat().st_mode))
                temp_path.replace(report)
            finally:
                temp_path.unlink(missing_ok=True)
        return step
    finally:
        os.close(directory)


def nonempty(value):
    value = value.strip()
    if not value:
        raise argparse.ArgumentTypeError("Value must contain text.")
    return value


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("receipts", nargs="+", type=Path, help="Timing receipt files or directories for this step only.")
    parser.add_argument("--report", type=Path, default=Path(__file__).with_name("PERFORMANCE.html"))
    parser.add_argument("--title", required=True, type=nonempty, help="Short optimization step name.")
    parser.add_argument("--change", required=True, type=nonempty, help="What changed relative to the previous step.")
    parser.add_argument("--revision", required=True, type=nonempty, help="Tested source revision.")
    parser.add_argument("--date", required=True, type=lambda v: date.fromisoformat(v).isoformat(), help="Measurement date (YYYY-MM-DD).")
    parser.add_argument("--parity", required=True, type=nonempty, help="Result of comparing reconstructed output, or 'Unverified'.")
    parser.add_argument("--clip-parity", nargs=2, action="append", default=[], metavar=("CLIP_ID", "RESULT"),
                        type=nonempty, help="Optional clip-specific measured output comparison. Repeat per clip.")
    parser.add_argument("--output-comparison", type=Path,
                        help="Paired 2D and reconstructed-motion comparison JSON for these exact phone runs.")
    parser.add_argument("--closing-control", type=Path, help="Later stock rerun receipts, supplied on the opening stock arm.")
    parser.add_argument("--experiment", type=nonempty,
                        help="Shared ID for a controlled series varying bat head and serial or concurrent scheduling.")
    parser.add_argument("--conditions", default="", help="Optional timing or device context.")
    parser.add_argument("--partial", action="store_true", help="Label a subset of baseline clips or a shortened run series.")
    args = parser.parse_args()
    try:
        step = append(args)
    except (ValueError, OSError, KeyError, TypeError) as error:
        parser.exit(1, f"Could not append performance step: {error}\n")
    print(f"Recorded {step['id']} ({len(step['clips'])} clips) in {args.report}")


if __name__ == "__main__":
    main()
