#!/usr/bin/env python3
"""Check a MetsMocap iPhone beta archive and any bundled Film Room clips."""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import plistlib
import sys

from generate_project import safe_member, sample_entries, sha256


def verify_samples(app: Path, manifest_hash: str | None, required: bool) -> set[Path]:
    if manifest_hash is None:
        if required:
            raise ValueError("The archive lacks the required Film Room library")
        return set()
    directory = safe_member(app, "FilmRoomSamples")
    entries = sample_entries(directory)
    if entries["Samples.json"] != manifest_hash:
        raise ValueError("Film Room manifest differs from the build receipt")
    for name, digest in entries.items():
        if name != "Samples.json" and sha256(directory / name) != digest:
            raise ValueError(f"Film Room clip checksum mismatch: {name}")
    paths = {directory / name for name in entries}
    paths.add(directory)
    return paths


def check_archive(archive: Path, bundle_id: str, require_match: bool, require_samples: bool = False,
                  require_capture_backup: bool = False, competition_origin: str | None = None) -> str:
    apps = list((archive / "Products/Applications").glob("*.app"))
    if len(apps) != 1:
        raise ValueError("Expected one iOS app in Products/Applications")
    app = apps[0].resolve()
    info = plistlib.loads((app / "Info.plist").read_bytes())
    config = json.loads((app / "benchmark-config.json").read_text())
    privacy = plistlib.loads((app / "PrivacyInfo.xcprivacy").read_bytes())
    reasons = {x["NSPrivacyAccessedAPIType"]: x["NSPrivacyAccessedAPITypeReasons"]
               for x in privacy["NSPrivacyAccessedAPITypes"]}
    if info.get("CFBundleIdentifier") != bundle_id or info.get("CFBundleDisplayName") != "MetsMocap":
        raise ValueError("Unexpected bundle ID or iPhone display name")
    if info.get("UIFileSharingEnabled") or info.get("LSSupportsOpeningDocumentsInPlace"):
        raise ValueError("The beta exposes its diagnostic documents to Files")
    if not info.get("NSCameraUsageDescription") or not info.get("NSMotionUsageDescription"):
        raise ValueError("The capture permission descriptions are missing")
    if not info.get("CFBundleIcons", {}).get("CFBundlePrimaryIcon", {}).get("CFBundleIconName"):
        raise ValueError("The archive does not contain a compiled primary app icon")
    if config["defaultMode"] != "camera" or any(config[k] is not None for k in
            ("videoName", "videoSHA256", "fixtureDirectory")):
        raise ValueError("Private benchmarking inputs are enabled")
    if "CA92.1" not in reasons.get("NSPrivacyAccessedAPICategoryUserDefaults", []) or "35F9.1" not in reasons.get("NSPrivacyAccessedAPICategorySystemBootTime", []):
        raise ValueError("Missing privacy declarations for local settings or timing")
    if require_capture_backup:
        if not info.get("MetsMocapCaptureBucket") or not info.get("MetsMocapCaptureBroker", "").startswith("https://"):
            raise ValueError("The archive lacks the staff capture bucket or device enrollment endpoint")
        declared = {item["NSPrivacyCollectedDataType"] for item in privacy["NSPrivacyCollectedDataTypes"]
                    if "NSPrivacyCollectedDataTypePurposeAppFunctionality" in item["NSPrivacyCollectedDataTypePurposes"]}
        if not {"NSPrivacyCollectedDataTypePhotosorVideos", "NSPrivacyCollectedDataTypeDeviceID"} <= declared:
            raise ValueError("Camera backup privacy disclosures are missing")
    configured_origin = info.get("MetsMocapCompetitionOrigin")
    if competition_origin and configured_origin != competition_origin:
        raise ValueError("Unexpected competition service origin")
    if configured_origin:
        if not configured_origin.startswith("https://"):
            raise ValueError("The competition service requires HTTPS")
        disclosed = {item["NSPrivacyCollectedDataType"] for item in privacy["NSPrivacyCollectedDataTypes"]
                     if item.get("NSPrivacyCollectedDataTypeLinked") is True
                     and item.get("NSPrivacyCollectedDataTypeTracking") is False
                     and "NSPrivacyCollectedDataTypePurposeAppFunctionality" in item["NSPrivacyCollectedDataTypePurposes"]}
        if not {"NSPrivacyCollectedDataTypeUserID", "NSPrivacyCollectedDataTypeGameplayContent"} <= disclosed:
            raise ValueError("Competition privacy disclosures are missing")
    for name in ("R2Hitter.mlmodelc", "RTMPoseL.mlmodelc", "R2Bat.mlmodelc", "RedshiftSwingPhone.mlmodelc",
                 "scaler.json", "schema.json", "Assets.car", "R2-Ultralytics-AGPL-3.0.txt",
                 "MMPose-APACHE-2.0.txt", "RTMPose.md"):
        if not (app / name).exists():
            raise ValueError(f"Missing app resource: {name}")
    sample_paths = verify_samples(app, config["sampleManifestSHA256"], require_samples)
    for path in app.rglob("*"):
        if path.name == "MetsMocap-Competition.json":
            raise ValueError("A competition pairing file is bundled")
        if path in sample_paths:
            continue
        if path.suffix.lower() == ".json" and path.stat().st_size <= 32768:
            obj = json.loads(path.read_text())
            if isinstance(obj, dict) and {"origin", "code"} <= obj.keys():
                raise ValueError(f"A competition credential is bundled: {path.relative_to(app)}")
            if isinstance(obj, dict) and {"bucket", "prefix"} <= obj.keys() and ("fields" in obj or "token" in obj):
                raise ValueError(f"A tester upload credential is bundled: {path.relative_to(app)}")
        if (path.name in {"FilmRoomSamples", "field", "Samples.json"} or (app / "FilmRoomSamples") in path.parents
                or path.name.endswith(".input.json") or path.suffix.lower() in {".mov", ".mp4", ".m4v", ".avi", ".mkv", ".webm", ".npz"}):
            raise ValueError(f"Unexpected video or private fixture: {path.relative_to(app)}")
    receipts = (app / "SHA256SUMS").read_text() + json.dumps(config)
    if any(fragment in receipts for fragment in ("/Users/", "/private/tmp/", "/Volumes/", "/Validation/field/")):
        raise ValueError("The bundle receipt contains a private path or validation filename")
    if require_match:
        if not config["matchLibraryManifestSHA256"] or not config["replayRigManifestSHA256"]:
            raise ValueError("The archive lacks the Swing Match library or rigs")
        catalog = json.loads((app / "MatchLibrary/library.json").read_text())
        schema = json.loads((app / "schema.json").read_text())["checkpoint"]
        if catalog["checkpointSHA256"] != schema["source_checkpoint_sha256"] or catalog["checkpointStep"] != schema["source_checkpoint_step"]:
            raise ValueError("The roster and reconstruction checkpoint differ")
        for name in ("MetsMan.scn", "SkylineBat.scn"):
            if not (app / "ReplayRigs" / name).is_file():
                raise ValueError(f"Missing Swing Match mesh: {name}")
    return f"{info['CFBundleDisplayName']} {info['CFBundleShortVersionString']} ({info['CFBundleVersion']}) · {bundle_id}"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--bundle-id", default="com.nymets.metsmocap")
    parser.add_argument("--require-match", action="store_true")
    parser.add_argument("--require-samples", action="store_true", help="Require a verified Film Room library in the archive")
    parser.add_argument("--require-capture-backup", action="store_true", help="Require paired staff camera backup")
    parser.add_argument("--require-competition", metavar="HTTPS_ORIGIN", help="Verify the configured competition service and privacy disclosures")
    args = parser.parse_args()
    try:
        print(check_archive(args.archive, args.bundle_id, args.require_match, args.require_samples,
                            args.require_capture_backup, args.require_competition))
    except (OSError, ValueError, KeyError, plistlib.InvalidFileException) as error:
        print(f"Archive check failed: {error}", file=sys.stderr)
        sys.exit(1)
