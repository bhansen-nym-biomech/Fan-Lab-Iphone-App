#!/usr/bin/env python3
"""Generate an isolated iOS benchmark; private assets stay in ignored build-openside/."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import shutil
import sys

NAME = "FanLabOpenSideBenchmark"
HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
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


def array(values: list[str]) -> str:
    return "(" + ",".join(values) + ("," if values else "") + ")"


def write_project(output: Path, sources: list[Path], resources: list[Path], models: list[Path]) -> None:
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
        "PRODUCT_NAME": "$(TARGET_NAME)", "PRODUCT_BUNDLE_IDENTIFIER": "com.example.fanlab.opensidebenchmark",
        "SDKROOT": "iphoneos", "SUPPORTED_PLATFORMS": "iphoneos iphonesimulator",
        "IPHONEOS_DEPLOYMENT_TARGET": "18.0", "TARGETED_DEVICE_FAMILY": "1",
        "SWIFT_VERSION": "5.0", "SWIFT_OPTIMIZATION_LEVEL": "-O",
        "SWIFT_COMPILATION_MODE": "wholemodule", "DEBUG_INFORMATION_FORMAT": "dwarf-with-dsym",
        "CODE_SIGN_STYLE": "Automatic", "DEVELOPMENT_TEAM": "",
        "GENERATE_INFOPLIST_FILE": "NO", "INFOPLIST_FILE": "Info.plist",
        "CURRENT_PROJECT_VERSION": "1", "MARKETING_VERSION": "1.0",
        "SUPPORTS_MACCATALYST": "NO", "ENABLE_USER_SCRIPT_SANDBOXING": "YES",
        "CLANG_ENABLE_MODULES": "YES", "CLANG_ENABLE_OBJC_ARC": "YES",
        "LD_RUNPATH_SEARCH_PATHS": "$(inherited) @executable_path/Frameworks",
    }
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
        "CFBundleDevelopmentRegion": "en", "CFBundleDisplayName": "Open Side Benchmark",
        "CFBundleExecutable": "$(EXECUTABLE_NAME)", "CFBundleIdentifier": "$(PRODUCT_BUNDLE_IDENTIFIER)",
        "CFBundleInfoDictionaryVersion": "6.0", "CFBundleName": "$(PRODUCT_NAME)",
        "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "$(MARKETING_VERSION)",
        "CFBundleVersion": "$(CURRENT_PROJECT_VERSION)", "LSRequiresIPhoneOS": True,
        "NSCameraUsageDescription": "Record benchmark frames to measure on-device swing reconstruction.",
        "NSMotionUsageDescription": "Verify the benchmark camera stays in its supported upright landscape orientation.",
        "UILaunchScreen": {}, "UIFileSharingEnabled": True, "LSSupportsOpeningDocumentsInPlace": True,
        "UISupportedInterfaceOrientations": ["UIInterfaceOrientationPortrait", "UIInterfaceOrientationLandscapeLeft", "UIInterfaceOrientationLandscapeRight"],
        "UIApplicationSceneManifest": {"UIApplicationSupportsMultipleScenes": False},
    }
    (output / "Info.plist").write_bytes(plistlib.dumps(info))


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--package-root", type=Path, required=True, help="Private extracted AppleHitting directory")
    parser.add_argument("--video", type=Path, help="Optional private source video; bundled as benchmark.mov")
    parser.add_argument("--side", choices=("R", "L"), default="R")
    args = parser.parse_args()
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
    output = ROOT / "build-openside"
    # This is the only generated location. Never remove or modify the private package.
    if output.is_symlink():
        raise ValueError("build-openside must not be a symlink")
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
        source_hashes[relative] = sha256(target)
        sources.append(target)
    for relative in MODELS:
        target = output / "Models" / Path(relative).name
        copy_verified(package, relative, target, entries)
        models.append(target)
    for relative in ("Redshift/Model/scaler.json", "Redshift/Model/schema.json", "RELEASE.json", "Redshift/Validation/field"):
        target = output / "Resources" / Path(relative).name
        copy_verified(package, relative, target, entries)
        resources.append(target)
    checksums = output / "Resources/SHA256SUMS"
    shutil.copyfile(package / "SHA256SUMS", checksums)
    if sha256(checksums) != manifest_hash:
        raise ValueError("SHA256SUMS changed during generation")
    resources.append(checksums)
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
        "packageRelease": release.get("models", {}).get("redshift", {}).get("release", "AppleHitting"),
        "packageManifestSHA256": manifest_hash, "packageReleaseSHA256": entries["RELEASE.json"],
        "packageReleaseMetadata": release, "videoName": "benchmark.mov" if args.video else None,
        "videoSHA256": video_hash, "battingSide": args.side, "fixtureDirectory": "field",
        "defaultMode": "video" if args.video else "fixture-1",
        "verifiedPackageFiles": len(entries), "packageFileSHA256": entries,
        "benchmarkSourceSHA256": source_hashes,
        "generatorSHA256": sha256(Path(__file__)),
        "modelPackaging": "Xcode compiles mlpackage; supplied mlmodelc files are not bundled",
        "measurementScope": "Standalone benchmark UI and renderer, not the production app UI",
    }
    config_path = output / "Resources/benchmark-config.json"
    config_path.write_text(json.dumps(config, indent=2, sort_keys=True) + "\n")
    resources.append(config_path)
    write_project(output, sources, resources, models)
    print(f"Verified {len(entries)} package files; manifest SHA256 {manifest_hash}")
    print(output / (NAME + ".xcodeproj"))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as error:
        print(f"Generation failed: {error}", file=sys.stderr)
        sys.exit(1)
