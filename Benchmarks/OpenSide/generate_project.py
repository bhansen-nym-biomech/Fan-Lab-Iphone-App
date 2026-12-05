#!/usr/bin/env python3
"""Generate an isolated iOS benchmark; private assets stay in ignored build-openside/."""
from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import shutil
import subprocess
import sys

from profile_adapters import instrument_adapter
from tracking_variants import HITTER_LOCATOR_STRIDES, use_buffered_hitter_locator

NAME = "FanLabOpenSideBenchmark"
HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
DEFAULT_BAT_ENDPOINT_PACKAGE = ROOT / "private-data/Models/BatEndpoints/R2Bat.mlpackage"
MODELS = (
    "Models/Hitter/R2Hitter.mlpackage",
    "Models/Body/RTMPoseL.mlpackage",
    "Models/Bat/R2Bat.mlpackage",
    "Redshift/Model/RedshiftSwingPhone.mlpackage",
)


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def safe_member(root: Path, name: str) -> Path:
    parts = PurePosixPath(name).parts
    if (not parts or name.startswith("/") or "\\" in name
            or any(part in (".", "..") for part in name.split("/"))
            or any(not part for part in name.split("/"))):
        raise ValueError(f"Unsafe package path: {name!r}")
    result = root
    for part in parts:
        result = result / part
        if result.is_symlink():
            raise ValueError(f"Package symlinks are not accepted: {name!r}")
    if not result.resolve().is_relative_to(root):
        raise ValueError(f"Package path escapes root: {name!r}")
    return result


def verify_package(root: Path) -> tuple[dict[str, str], str]:
    manifest = safe_member(root, "SHA256SUMS")
    raw = manifest.read_bytes()
    entries: dict[str, str] = {}
    for number, line in enumerate(raw.decode("utf-8").splitlines(), 1):
        if not line.strip():
            continue
        match = re.fullmatch(r"([0-9a-fA-F]{64}) [ *](.+)", line)
        if not match:
            raise ValueError(f"Invalid SHA256SUMS line {number}")
        digest, name = match.groups()
        if name in entries:
            raise ValueError(f"Duplicate SHA256SUMS entry: {name}")
        source = safe_member(root, name)
        if not source.is_file():
            raise ValueError(f"Missing package file: {name}")
        if sha256(source) != digest.lower():
            raise ValueError(f"Package checksum mismatch: {name}")
        entries[name] = digest.lower()
    if not entries:
        raise ValueError("SHA256SUMS is empty")
    return entries, hashlib.sha256(raw).hexdigest()


def copy_verified(root: Path, relative: str, target: Path, entries: dict[str, str]) -> None:
    source = safe_member(root, relative)
    if source.is_dir():
        if target.is_symlink():
            raise ValueError(f"Generated target must not be a symlink: {target}")
        if target.exists():
            shutil.rmtree(target)
        target.mkdir(parents=True, exist_ok=True)
        for child in sorted(source.iterdir()):
            copy_verified(root, relative + "/" + child.name, target / child.name, entries)
        return
    if relative not in entries:
        raise ValueError(f"Selected resource is absent from SHA256SUMS: {relative}")
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(source, target)
    if sha256(target) != entries[relative]:
        raise ValueError(f"Copied resource checksum mismatch: {relative}")


def quote(value: object) -> str:
    return json.dumps(str(value), ensure_ascii=True)


def stage_mixed_body(package: Path, target: Path, body_release: dict) -> dict:
    """Stage the matched November 25 RTMPose export under the existing resource name."""
    from bat_endpoint_model import package_files, tree_digest

    source_hash = "62425affc6b9edba8f8a65f55f5e278fec5d905d0c90578e0f8503bdf3954587"
    stock_hash = "41dcc8db65a229990a14dd97e47c945036dc9297298ded8de0900eed7ec2bdad"
    mixed_hash = "bd9694f902d1782acb1f9599f9209db15db40e873312c5b939214896254800a0"
    stock = package / "Models/Body/RTMPoseL.mlpackage"
    if body_release.get("source_sha256") != source_hash or tree_digest(package_files(stock)) != stock_hash:
        raise ValueError("Mixed body export requires the verified November 25 FP32 RTMPose-L source release")
    default = package.parent / "body/RTMPoseMixed.mlpackage"
    candidate = Path(os.environ.get("METSMOCAP_MIXED_BODY_PACKAGE") or default).expanduser()
    files = package_files(candidate)
    if tree_digest(files) != mixed_hash:
        raise ValueError("Mixed body package differs from the verified FP16 backbone and FP32 joint head")
    entries = {candidate.name + "/" + name: digest for name, digest in files.items()}
    copy_verified(candidate.parent.resolve(), candidate.name, target, entries)
    if tree_digest(package_files(target)) != mixed_hash:
        raise ValueError("Staged mixed body package failed checksum verification")
    return {"sourceONNXSHA256": source_hash, "sourcePackageTreeSHA256": stock_hash,
            "candidatePackageTreeSHA256": mixed_hash, "computeUnits": "cpuAndGPU"}


def sample_entries(root: Path) -> dict[str, str]:
    manifest = safe_member(root, "Samples.json").read_bytes()
    rows = json.loads(manifest)
    if not isinstance(rows, list) or not rows:
        raise ValueError("Expected a nonempty list in Samples.json")
    entries = {}
    sample_ids = set()
    for row in rows:
        if not isinstance(row, dict) or not all(isinstance(row.get(key), str)
                for key in ("id", "title", "group", "file", "side", "sha256")):
            raise ValueError("Invalid Film Room sample metadata")
        name, sample_id = row["file"], row["id"]
        if name != Path(name).name or Path(name).suffix.lower() not in (".mov", ".mp4", ".m4v"):
            raise ValueError(f"Invalid sample filename: {name}")
        if not safe_member(root, name).is_file():
            raise ValueError(f"Missing Film Room clip: {name}")
        if name in entries or not sample_id or sample_id in sample_ids:
            raise ValueError(f"Duplicate or empty sample identity: {sample_id}, {name}")
        if not re.fullmatch(r"[0-9a-f]{64}", row["sha256"]):
            raise ValueError(f"Invalid Film Room clip checksum: {name}")
        if any(type(row.get(key)) is not int for key in ("startFrame", "frames", "frameCount")):
            raise ValueError(f"Invalid Film Room frame metadata: {sample_id}")
        if any(type(row.get(key)) not in (float, int) or not math.isfinite(row[key]) or row[key] <= 0
               for key in ("fps", "durationSeconds")):
            raise ValueError(f"Invalid Film Room timing metadata: {sample_id}")
        if row["side"] not in ("L", "R") or not 0 <= row["startFrame"] < row["frames"]:
            raise ValueError(f"Invalid source side or start for sample {sample_id}")
        if row["startFrame"] != 0 or row["frameCount"] < 2 or row["frames"] < 2:
            raise ValueError(f"Film Room requires a complete playable source clip: {sample_id}")
        sample_ids.add(sample_id)
        entries[name] = row["sha256"]
    entries["Samples.json"] = hashlib.sha256(manifest).hexdigest()
    return entries


def bundle_samples(root: Path, target: Path) -> str:
    entries = sample_entries(root)
    if target.resolve() == root or target.resolve() in root.parents:
        raise ValueError("Film Room source and staging directories must be separate")
    if target.is_symlink():
        raise ValueError("Sample output directory must not be a symlink")
    if target.exists():
        shutil.rmtree(target)
    for name in entries:
        copy_verified(root, name, target / name, entries)
    return entries["Samples.json"]


def array(values: list[str]) -> str:
    return "(" + ",".join(values) + ("," if values else "") + ")"


def write_project(output: Path, sources: list[Path], resources: list[Path], models: list[Path],
                  testflight: bool, build_number: int, bundle_id: str, bat_batch_size: int = 1,
                  capture_bucket: str | None = None, capture_broker: str | None = None,
                  competition_origin: str | None = None, simulator_preview: bool = False,
                  attest_environment: str | None = None) -> None:
    objects: dict[str, str] = {}

    def uid(key: str) -> str:
        return hashlib.sha256(key.encode()).hexdigest()[:24].upper()

    def obj(key: str, text: str) -> str:
        ident = uid(key)
        objects[ident] = text
        return ident

    refs, source_builds, resource_builds = [], [], []
    for path in sources + models + resources:
        relative = path.relative_to(output).as_posix()
        kind = ("sourcecode.swift" if path.suffix == ".swift" else
                "folder.mlpackage" if path.suffix == ".mlpackage" else
                "folder.assetcatalog" if path.suffix == ".xcassets" else
                "folder" if path.is_dir() else
                "text.json" if path.suffix == ".json" else
                "video.quicktime" if path.suffix == ".mov" else "text")
        ref = obj("file:" + relative, "{isa=PBXFileReference;lastKnownFileType=" + kind
                  + ";path=" + quote(relative) + ';sourceTree="<group>";}')
        refs.append(ref)
        build = obj("build:" + relative, "{isa=PBXBuildFile;fileRef=" + ref + ";}")
        (source_builds if path in sources or path in models else resource_builds).append(build)
    product = obj("product", "{isa=PBXFileReference;explicitFileType=wrapper.application;"
                  "includeInIndex=0;path=" + NAME + ".app;sourceTree=BUILT_PRODUCTS_DIR;}")
    products = obj("products", "{isa=PBXGroup;children=" + array([product])
                   + ';name=Products;sourceTree="<group>";}')
    group = obj("group", "{isa=PBXGroup;children=" + array(refs + [products]) + ';sourceTree="<group>";}')
    phases = [obj("sources", "{isa=PBXSourcesBuildPhase;buildActionMask=2147483647;files="
                  + array(source_builds) + ";runOnlyForDeploymentPostprocessing=0;}"),
              obj("frameworks", "{isa=PBXFrameworksBuildPhase;buildActionMask=2147483647;"
                  "files=();runOnlyForDeploymentPostprocessing=0;}"),
              obj("resources", "{isa=PBXResourcesBuildPhase;buildActionMask=2147483647;files="
                  + array(resource_builds) + ";runOnlyForDeploymentPostprocessing=0;}")]
    settings = {
        "PRODUCT_NAME": "$(TARGET_NAME)", "PRODUCT_BUNDLE_IDENTIFIER": bundle_id,
        "SDKROOT": "iphoneos", "SUPPORTED_PLATFORMS": "iphoneos iphonesimulator",
        "IPHONEOS_DEPLOYMENT_TARGET": "18.0", "TARGETED_DEVICE_FAMILY": "1",
        "SWIFT_VERSION": "5.0", "SWIFT_OPTIMIZATION_LEVEL": "-O",
        "SWIFT_COMPILATION_MODE": "wholemodule", "DEBUG_INFORMATION_FORMAT": "dwarf-with-dsym",
        "CODE_SIGN_STYLE": "Automatic", "DEVELOPMENT_TEAM": "",
        "GENERATE_INFOPLIST_FILE": "NO", "INFOPLIST_FILE": "Info.plist",
        "CURRENT_PROJECT_VERSION": str(build_number), "MARKETING_VERSION": "1.0",
        "SUPPORTS_MACCATALYST": "NO", "ENABLE_USER_SCRIPT_SANDBOXING": "YES",
        "CLANG_ENABLE_MODULES": "YES", "CLANG_ENABLE_OBJC_ARC": "YES",
        "LD_RUNPATH_SEARCH_PATHS": "$(inherited) @executable_path/Frameworks",
    }
    if simulator_preview:
        settings["SDKROOT"] = "iphonesimulator"
        settings["SUPPORTED_PLATFORMS"] = "iphonesimulator"
    if attest_environment:
        (output / "Device.entitlements").write_bytes(plistlib.dumps({
            "com.apple.developer.devicecheck.appattest-environment": attest_environment,
        }))
        settings['"CODE_SIGN_ENTITLEMENTS[sdk=iphoneos*]"'] = "Device.entitlements"
    if testflight:
        settings["ASSETCATALOG_COMPILER_APPICON_NAME"] = "AppIcon"
    if bat_batch_size == 4:
        settings["SWIFT_ACTIVE_COMPILATION_CONDITIONS"] = "$(inherited) METSMOCAP_BAT_BATCH_FOUR"
    config = obj("release", "{isa=XCBuildConfiguration;name=Release;buildSettings={"
                 + "".join(key + "=" + quote(value) + ";" for key, value in settings.items()) + "};}")
    configs = obj("configs", "{isa=XCConfigurationList;buildConfigurations=" + array([config])
                  + ";defaultConfigurationIsVisible=0;defaultConfigurationName=Release;}")
    target = obj("target", "{isa=PBXNativeTarget;buildConfigurationList=" + configs
                 + ";buildPhases=" + array(phases) + ";buildRules=();dependencies=();name=" + NAME
                 + ";productName=" + NAME + ";productReference=" + product
                 + ';productType="com.apple.product-type.application";}')
    project_config = obj("project-release", "{isa=XCBuildConfiguration;name=Release;buildSettings={};}")
    project_configs = obj("project-configs", "{isa=XCConfigurationList;buildConfigurations="
                          + array([project_config]) + ";defaultConfigurationIsVisible=0;defaultConfigurationName=Release;}")
    project = obj("project", "{isa=PBXProject;attributes={LastUpgradeCheck=2600;};buildConfigurationList="
                  + project_configs + ';compatibilityVersion="Xcode 14.0";developmentRegion=en;'
                  "hasScannedForEncodings=0;knownRegions=(en,Base);mainGroup=" + group
                  + ";productRefGroup=" + products + ';projectDirPath="";projectRoot="";targets='
                  + array([target]) + ";}")
    directory = output / (NAME + ".xcodeproj")
    directory.mkdir(parents=True, exist_ok=True)
    (directory / "project.pbxproj").write_text("// !$*UTF8*$!\n{archiveVersion=1;classes={};objectVersion=56;objects={\n"
        + "\n".join(ident + "=" + value + ";" for ident, value in sorted(objects.items()))
        + "\n};rootObject=" + project + ";}\n")
    ref = (f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{target}" '
           f'BuildableName="{NAME}.app" BlueprintName="{NAME}" ReferencedContainer="container:{NAME}.xcodeproj"/>')
    scheme = f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2600" version="1.3">
<BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">{ref}</BuildActionEntry></BuildActionEntries></BuildAction>
<LaunchAction buildConfiguration="Release" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" allowLocationSimulation="YES"><BuildableProductRunnable runnableDebuggingMode="0">{ref}</BuildableProductRunnable></LaunchAction>
<ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES"><BuildableProductRunnable runnableDebuggingMode="0">{ref}</BuildableProductRunnable></ProfileAction>
<AnalyzeAction buildConfiguration="Release"/><ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>
'''
    schemes = directory / "xcshareddata/xcschemes"
    schemes.mkdir(parents=True, exist_ok=True)
    (schemes / (NAME + ".xcscheme")).write_text(scheme)
    info = {
        "CFBundleDevelopmentRegion": "en", "CFBundleDisplayName": "MetsMocap" if testflight else "Open Side Benchmark",
        "CFBundleExecutable": "$(EXECUTABLE_NAME)", "CFBundleIdentifier": "$(PRODUCT_BUNDLE_IDENTIFIER)",
        "CFBundleInfoDictionaryVersion": "6.0", "CFBundleName": "$(PRODUCT_NAME)",
        "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "$(MARKETING_VERSION)",
        "CFBundleVersion": "$(CURRENT_PROJECT_VERSION)", "LSRequiresIPhoneOS": True,
        "NSCameraUsageDescription": "Record benchmark frames to measure on-device swing reconstruction.",
        "NSMotionUsageDescription": "Keep your recorded swing upright in either landscape orientation.",
        "UILaunchScreen": {}, "UIFileSharingEnabled": not testflight, "LSSupportsOpeningDocumentsInPlace": not testflight,
        "UISupportedInterfaceOrientations": ["UIInterfaceOrientationLandscapeLeft", "UIInterfaceOrientationLandscapeRight"],
        "UIApplicationSceneManifest": {"UIApplicationSupportsMultipleScenes": False},
    }
    if testflight:
        # Networking uses the operating system's HTTPS implementation.
        info["ITSAppUsesNonExemptEncryption"] = False
    if capture_bucket:
        info["MetsMocapCaptureBucket"] = capture_bucket
        info["NSCameraUsageDescription"] = "Record swings for replay. Camera video, tracking and match results sync automatically to private Mets staff storage."
    if capture_broker:
        info["MetsMocapCaptureBroker"] = capture_broker
    if competition_origin:
        info["MetsMocapCompetitionOrigin"] = competition_origin
    (output / "Info.plist").write_bytes(plistlib.dumps(info))


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile-inference", action="store_true",
                        help="Time model predictions, their full processing stages and video reading in each clip receipt")
    bat_model = parser.add_mutually_exclusive_group()
    bat_model.add_argument("--bat-endpoint-package", type=Path,
                           help="Verified score, tip and knob package (defaults to METSMOCAP_BAT_ENDPOINT_PACKAGE "
                                "or private-data/Models/BatEndpoints/R2Bat.mlpackage)")
    bat_model.add_argument("--stock-bat", action="store_true",
                           help="Reproduce the original bat model with rectangle, tip and knob")
    parser.add_argument("--concurrent-tracking", action="store_true",
                        help="Run the bat stage alongside hitter localization and body pose for each video frame")
    parser.add_argument("--bat-compute-units", choices=("default", "cpuAndNeuralEngine"), default="default",
                        help="Set the compute units allowed for the bat detector")
    parser.add_argument("--hitter-locator-stride", type=int, choices=HITTER_LOCATOR_STRIDES,
                        help="Frames between hitter detections (default 3, or 1 for concurrent and bat-batch experiments)")
    parser.add_argument("--bat-batch-size", type=int, choices=(1, 4), default=1,
                        help="Number of successive saved-video frames per bat prediction call")
    parser.add_argument("--package-root", type=Path, required=True, help="Private extracted AppleHitting directory")
    parser.add_argument("--video", type=Path, help="Optional private source video; bundled as benchmark.mov")
    parser.add_argument("--samples", type=Path, help="Local Film Room directory with Samples.json and the source clips")
    parser.add_argument("--rigs", type=Path, help="Native replay meshes, material resources and SHA256SUMS")
    parser.add_argument("--match-library", type=Path, help="Private roster catalog, pose arrays and SHA256SUMS (requires --rigs)")
    parser.add_argument("--studio-image", type=Path, help="Optional private replay studio PNG")
    parser.add_argument("--app-icon", type=Path, help="Private PNG artwork to composite into the TestFlight icon")
    parser.add_argument("--testflight", action="store_true", help="Generate the camera-first beta with optional Film Room samples")
    parser.add_argument("--bundle-id", help="Explicit App ID for the Apple team (TestFlight defaults to com.nymets.metsmocap)")
    parser.add_argument("--build-number", type=int, help="Positive CFBundleVersion (default 10 for local builds, 11 for the beta)")
    parser.add_argument("--capture-bucket", help="Private Cloud Storage bucket for optional camera uploads")
    parser.add_argument("--capture-broker", help="Capture-sync service address")
    parser.add_argument("--competition-origin", help="Global favorite-Met leaderboard service address")
    parser.add_argument("--simulator-preview", action="store_true", help="Generate a simulator-only project that can use loopback preview services")
    parser.add_argument("--app-attest-environment", choices=("development", "production"), help="Apple App Attest entitlement for signed device builds")
    parser.add_argument("--redshift-cpu-only", action="store_true",
                        help="Use CPU for the 3D model on phones where the dynamic Metal graph aborts")
    body_precision = parser.add_mutually_exclusive_group()
    body_precision.add_argument("--mixed-precision-body", action="store_true",
                                help="Use the verified RTMPose-L FP16 backbone and FP32 joint head (serial default)")
    body_precision.add_argument("--fp32-body", dest="mixed_precision_body", action="store_false",
                                help="Use the FP32 RTMPose-L model from the handoff (historical controls)")
    parser.set_defaults(mixed_precision_body=None)
    parser.add_argument("--side", choices=("R", "L"), default="R")
    args = parser.parse_args()
    build_number = args.build_number if args.build_number is not None else (11 if args.testflight else 10)
    bundle_id = args.bundle_id or ("com.nymets.metsmocap" if args.testflight else "com.example.fanlab.opensidebenchmark")
    if not re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", bundle_id):
        parser.error("--bundle-id must be an explicit reverse-DNS bundle identifier")
    if build_number <= 0:
        parser.error("--build-number must be positive")
    if args.capture_bucket and not re.fullmatch(r"[a-z0-9][a-z0-9-]{1,61}[a-z0-9]", args.capture_bucket):
        parser.error("--capture-bucket must be a bucket name containing lowercase letters, numbers or hyphens")
    def service_origin(value: str) -> bool:
        if re.fullmatch(r"https://[a-z0-9][a-z0-9.-]*\.run\.app", value):
            return True
        return args.simulator_preview and bool(re.fullmatch(r"http://127\.0\.0\.1:[1-9][0-9]{0,4}", value))

    if args.capture_broker and (not args.capture_bucket or not service_origin(args.capture_broker)):
        parser.error("--capture-broker requires --capture-bucket and a valid service address")
    if args.competition_origin and not service_origin(args.competition_origin):
        parser.error("--competition-origin requires a valid service address")
    if args.testflight and args.video:
        parser.error("--testflight excludes the standalone --video benchmark input")
    if args.app_icon and not args.testflight:
        parser.error("--app-icon is available for --testflight")
    if args.match_library and not args.rigs:
        parser.error("--match-library requires --rigs")
    serial_scalar = not args.concurrent_tracking and args.bat_batch_size == 1
    if args.hitter_locator_stride is None:
        args.hitter_locator_stride = 3 if serial_scalar else 1
    if args.mixed_precision_body is None:
        args.mixed_precision_body = serial_scalar
    if args.hitter_locator_stride > 1 and not serial_scalar:
        parser.error("A hitter locator stride greater than one requires scalar, serial bat tracking")
    if args.bat_batch_size > 1 and args.concurrent_tracking:
        parser.error("--bat-batch-size 4 requires serial hitter and body tracking")
    bat_endpoint_package = None
    if not args.stock_bat:
        selected = (args.bat_endpoint_package or os.environ.get("METSMOCAP_BAT_ENDPOINT_PACKAGE")
                    or DEFAULT_BAT_ENDPOINT_PACKAGE)
        bat_endpoint_package = Path(selected).expanduser()
        if not bat_endpoint_package.is_dir():
            parser.error(f"Missing tip-and-knob model at {bat_endpoint_package}. Supply the verified package with --bat-endpoint-package.")
        bat_endpoint_package = bat_endpoint_package.resolve(strict=True)
    package = args.package_root.expanduser().resolve(strict=True)
    entries, manifest_hash = verify_package(package)
    release_path = safe_member(package, "RELEASE.json")
    if "RELEASE.json" not in entries:
        raise ValueError("RELEASE.json must be covered by SHA256SUMS")
    release = json.loads(release_path.read_text())
    benchmark_sources = sorted(HERE.glob("*.swift"))
    if not benchmark_sources:
        raise ValueError("No benchmark Swift sources found beside this generator")
    adapters = [p.relative_to(package).as_posix() for p in sorted((package / "Integration").glob("*.swift"))]
    adapters += ["Redshift/Integration/HittingEndpoints.swift", "Redshift/Integration/PhoneSwingGrid.swift"]
    if not adapters or not any(p.startswith("Integration/") for p in adapters):
        raise ValueError("Package has no Integration Swift adapters")
    output = ROOT / ("build-openside-testflight" if args.testflight else "build-openside")
    # Only explicitly selected resources enter the TestFlight target.
    if output.is_symlink():
        raise ValueError("Generated output must not be a symlink")
    output.mkdir(exist_ok=True)
    sources, resources, models = [], [], []
    source_hashes = {}
    for source in benchmark_sources:
        target = output / "Sources/Benchmark" / source.name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, target)
        source_hashes["Benchmark/" + source.name] = sha256(target)
        sources.append(target)
    for relative in adapters:
        target = output / "Sources/Package" / relative
        copy_verified(package, relative, target, entries)
        if args.redshift_cpu_only and relative == "Redshift/Integration/HittingEndpoints.swift":
            stock = "configuration.computeUnits = .cpuAndGPU"
            adapter = target.read_text()
            if adapter.count(stock) != 1:
                raise ValueError("Unrecognized Redshift compute configuration in verified adapter")
            target.write_text(adapter.replace(stock, "configuration.computeUnits = .cpuOnly"))
        if bat_endpoint_package or args.concurrent_tracking:
            from tracking_variants import apply_tracking_variant
            target.write_text(apply_tracking_variant(relative, target.read_text(),
                                                     endpoints_only=bat_endpoint_package is not None,
                                                     concurrent=args.concurrent_tracking))
        if relative == "Integration/R2Detectors.swift" and args.hitter_locator_stride > 1:
            target.write_text(use_buffered_hitter_locator(target.read_text(), stride=args.hitter_locator_stride,
                                                          endpoints_only=bat_endpoint_package is not None))
        if relative == "Integration/R2Detectors.swift" and args.bat_compute_units != "default":
            from tracking_variants import apply_bat_compute_policy
            target.write_text(apply_bat_compute_policy(target.read_text(), args.bat_compute_units))
        if args.bat_batch_size == 4:
            if relative == "Integration/R2Detectors.swift":
                from tracking_variants import add_bat_batch_methods
                target.write_text(add_bat_batch_methods(target.read_text(), endpoints_only=bat_endpoint_package is not None))
            elif relative == "Integration/SwingReconstruction.swift":
                from bat_batch_reconstruction import stage_bat_batch_reconstruction
                target.write_text(stage_bat_batch_reconstruction(target.read_text()))
        if args.profile_inference:
            target.write_text(instrument_adapter(relative, target.read_text()))
        source_hashes[relative] = sha256(target)
        sources.append(target)
    endpoint_model = None
    body_model = None
    for relative in MODELS:
        target = output / "Models" / Path(relative).name
        if relative == "Models/Bat/R2Bat.mlpackage" and bat_endpoint_package:
            from bat_endpoint_model import stage_endpoint_model
            endpoint_model = stage_endpoint_model(bat_endpoint_package, package / relative, target)
        elif relative == "Models/Body/RTMPoseL.mlpackage" and args.mixed_precision_body:
            body_model = stage_mixed_body(package, target, release["models"]["body"])
        else:
            copy_verified(package, relative, target, entries)
        models.append(target)
    metadata = ["Redshift/Model/scaler.json", "Redshift/Model/schema.json", "RELEASE.json"]
    if not args.testflight:
        metadata.append("Redshift/Validation/field")
    for relative in metadata:
        target = output / "Resources" / Path(relative).name
        copy_verified(package, relative, target, entries)
        resources.append(target)
    checksums = output / "Resources/SHA256SUMS"
    icon_source_hash = None
    package_files = entries
    if args.testflight:
        acknowledgments = ("Licenses/R2-Ultralytics-AGPL-3.0.txt", "Notices/MMPose-APACHE-2.0.txt", "Notices/RTMPose.md")
        for relative in acknowledgments:
            target = output / "Resources" / Path(relative).name
            copy_verified(package, relative, target, entries)
            resources.append(target)
        for relative in ("Assets/Beta.xcassets", "PrivacyInfo.xcprivacy"):
            source = HERE / relative
            target = output / "Resources" / source.name
            if source.is_dir():
                shutil.copytree(source, target, dirs_exist_ok=True)
            else:
                shutil.copyfile(source, target)
                if relative == "PrivacyInfo.xcprivacy" and (args.competition_origin or args.capture_broker):
                    privacy = plistlib.loads(target.read_bytes())
                    categories = ["NSPrivacyCollectedDataTypeUserID", "NSPrivacyCollectedDataTypeGameplayContent"]
                    purposes = ["NSPrivacyCollectedDataTypePurposeAppFunctionality"]
                    if args.capture_broker:
                        categories.append("NSPrivacyCollectedDataTypeFitness")
                        purposes.append("NSPrivacyCollectedDataTypePurposeAnalytics")
                        for entry in privacy["NSPrivacyCollectedDataTypes"]:
                            entry["NSPrivacyCollectedDataTypePurposes"] = purposes
                    for category in categories:
                        privacy["NSPrivacyCollectedDataTypes"].append({
                            "NSPrivacyCollectedDataType": category, "NSPrivacyCollectedDataTypeLinked": True,
                            "NSPrivacyCollectedDataTypeTracking": False,
                            "NSPrivacyCollectedDataTypePurposes": purposes,
                        })
                    target.write_bytes(plistlib.dumps(privacy))
            resources.append(target)
        if args.app_icon:
            icon = args.app_icon.expanduser().resolve(strict=True)
            if icon.suffix.lower() != ".png":
                raise ValueError("--app-icon must name a PNG")
            icon_source_hash = sha256(icon)
            subprocess.run(["xcrun", "swift", "-module-cache-path", str(output / "IconModuleCache"),
                            str(HERE / "Distribution/PrepareAppIcon.swift"), str(icon),
                            str(output / "Resources/Beta.xcassets/AppIcon.appiconset/MetsMocap.png")],
                           check=True)
        else:
            icon_source_hash = sha256(output / "Resources/Beta.xcassets/AppIcon.appiconset/MetsMocap.png")
        # Keep the originating pack digest, but exclude private validation filenames
        # from the readable receipt and the camera report embedded in the archive.
        package_files = {k: v for k, v in entries.items() if k in metadata + adapters
                         or k in acknowledgments or any(k.startswith(model + "/") for model in MODELS)}
        checksums.write_text("".join(f"{digest}  {name}\n" for name, digest in sorted(package_files.items())))
    else:
        shutil.copyfile(package / "SHA256SUMS", checksums)
        if sha256(checksums) != manifest_hash:
            raise ValueError("SHA256SUMS changed during generation")
    resources.append(checksums)
    studio_source = args.studio_image
    local_studio = HERE / "Assets/ReplayStudio.png"
    if studio_source is None and not args.testflight and local_studio.is_file():
        studio_source = local_studio
    studio_hash = None
    if studio_source is not None:
        studio_source = studio_source.expanduser().resolve(strict=True)
        if studio_source.suffix.lower() != ".png":
            raise ValueError("--studio-image must name a PNG")
        studio = output / "Resources/ReplayStudio.png"
        shutil.copyfile(studio_source, studio)
        studio_hash = sha256(studio)
        resources.append(studio)
    sample_manifest_hash = None
    if args.samples:
        sample_dir = output / "Resources/FilmRoomSamples"
        sample_manifest_hash = bundle_samples(args.samples.expanduser().resolve(strict=True), sample_dir)
        resources.append(sample_dir)
    rig_manifest_hash = None
    match_manifest_hash = None
    if args.rigs:
        rig_root = args.rigs.expanduser().resolve(strict=True)
        rig_entries, rig_manifest_hash = verify_package(rig_root)
        rig_dir = output / "Resources/ReplayRigs"
        if rig_dir.is_symlink():
            raise ValueError("Replay rig output must not be a symlink")
        if rig_dir.exists():
            shutil.rmtree(rig_dir)
        for name in rig_entries:
            copy_verified(rig_root, name, rig_dir / name, rig_entries)
        resources.append(rig_dir)
    library = args.match_library
    local_library = HERE / "Assets/MatchLibrary"
    if library is None and args.rigs and not args.testflight and local_library.is_dir():
        library = local_library
    if library is not None:
        library = library.expanduser().resolve(strict=True)
        match_entries, match_manifest_hash = verify_package(library)
        catalog = json.loads((library / "library.json").read_text())
        checkpoint = json.loads((package / "Redshift/Model/schema.json").read_text())["checkpoint"]
        if (catalog["checkpointSHA256"] != checkpoint["source_checkpoint_sha256"]
                or catalog["checkpointStep"] != checkpoint["source_checkpoint_step"]
                or catalog["dimension"] != 2048):
            raise ValueError("Match library and Redshift model use different embedding spaces")
        match_dir = output / "Resources/MatchLibrary"
        if match_dir.is_symlink():
            raise ValueError("Match library output must not be a symlink")
        if match_dir.exists():
            shutil.rmtree(match_dir)
        for name in match_entries:
            copy_verified(library, name, match_dir / name, match_entries)
        resources.append(match_dir)
    video_hash = None
    if args.video:
        video = args.video.expanduser().resolve(strict=True)
        if not video.is_file():
            raise ValueError("--video must name a file")
        video_hash = sha256(video)
        target = output / "Resources/benchmark.mov"
        shutil.copyfile(video, target)
        if sha256(target) != video_hash:
            raise ValueError("Video changed while copying")
        resources.append(target)
    config = {
        "inferenceProfileVersion": 1 if args.profile_inference else None,
        "concurrentTracking": args.concurrent_tracking,
        "batComputeUnits": args.bat_compute_units,
        "batBatchSize": args.bat_batch_size,
        "hitterLocatorStride": args.hitter_locator_stride,
        "hitterHeldBoxPaddingFraction": 0.05 if args.hitter_locator_stride > 1 else 0,
        "batHead": "tip-knob" if endpoint_model is not None else "rectangle-tip-knob",
        "endpointModel": endpoint_model,
        "bodyPrecision": "fp16-backbone-fp32-head" if body_model else "fp32",
        "bodyModel": body_model,
        "packageRelease": release.get("models", {}).get("redshift", {}).get("release", "AppleHitting"),
        "packageManifestSHA256": manifest_hash, "packageReleaseSHA256": entries["RELEASE.json"],
        "packageReleaseMetadata": release, "videoName": "benchmark.mov" if args.video else None,
        "videoSHA256": video_hash, "battingSide": args.side, "fixtureDirectory": None if args.testflight else "field",
        "sampleManifestSHA256": sample_manifest_hash,
        "replayRigManifestSHA256": rig_manifest_hash,
        "matchLibraryManifestSHA256": match_manifest_hash,
        "replayStudioSHA256": studio_hash, "appIconSourceSHA256": icon_source_hash,
        "redshiftComputeUnits": "cpuOnly" if args.redshift_cpu_only else "cpuAndGPU",
        "defaultMode": "camera" if args.testflight else ("video" if args.video else "fixture-1"),
        "verifiedPackageFiles": len(entries), "packageFileSHA256": package_files,
        "benchmarkSourceSHA256": source_hashes,
        "generatorSHA256": sha256(Path(__file__)),
        "modelPackaging": "Xcode compiles mlpackage; supplied mlmodelc files are not bundled",
        "measurementScope": "Standalone benchmark UI and renderer, not the production app UI",
    }
    config_path = output / "Resources/benchmark-config.json"
    config_path.write_text(json.dumps(config, indent=2, sort_keys=True) + "\n")
    resources.append(config_path)
    write_project(output, sources, resources, models, args.testflight, build_number, bundle_id, args.bat_batch_size,
                  args.capture_bucket, args.capture_broker, args.competition_origin,
                  args.simulator_preview, args.app_attest_environment)
    print(f"Verified {len(entries)} package files; manifest SHA256 {manifest_hash}")
    print(output / (NAME + ".xcodeproj"))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"Generation failed: {error}", file=sys.stderr)
        sys.exit(1)
