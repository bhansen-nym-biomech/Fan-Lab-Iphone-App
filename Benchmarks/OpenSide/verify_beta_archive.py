#!/usr/bin/env python3
"""Check an archived camera-only iPhone beta before opening Xcode Organizer."""

import argparse
import json
from pathlib import Path
import plistlib
import sys


def check_archive(archive: Path, bundle_id: str, require_match: bool) -> str:
    apps = list((archive / "Products/Applications").glob("*.app"))
    if len(apps) != 1:
        raise ValueError("Expected one iOS app in Products/Applications")
    app = apps[0]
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
            ("videoName", "videoSHA256", "sampleManifestSHA256", "fixtureDirectory")):
        raise ValueError("Private benchmarking inputs are enabled")
    if "CA92.1" not in reasons.get("NSPrivacyAccessedAPICategoryUserDefaults", []) or "35F9.1" not in reasons.get("NSPrivacyAccessedAPICategorySystemBootTime", []):
        raise ValueError("Missing privacy declarations for local settings or timing")
    for name in ("R2Hitter.mlmodelc", "RTMPoseL.mlmodelc", "R2Bat.mlmodelc", "RedshiftSwingPhone.mlmodelc",
                 "scaler.json", "schema.json", "Assets.car", "R2-Ultralytics-AGPL-3.0.txt",
                 "MMPose-APACHE-2.0.txt", "RTMPose.md"):
        if not (app / name).exists():
            raise ValueError(f"Missing app resource: {name}")
    for path in app.rglob("*"):
        if path.name in {"FilmRoomSamples", "field", "Samples.json"} or path.name.endswith(".input.json") or path.suffix.lower() in {".mov", ".mp4", ".m4v", ".avi", ".mkv", ".webm", ".npz"}:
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
    args = parser.parse_args()
    try:
        print(check_archive(args.archive, args.bundle_id, args.require_match))
    except (OSError, ValueError, KeyError, plistlib.InvalidFileException) as error:
        print(f"Archive check failed: {error}", file=sys.stderr)
        sys.exit(1)
