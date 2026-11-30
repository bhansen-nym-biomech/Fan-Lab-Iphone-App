# Open-side iPhone benchmark

This is a standalone measurement app, `FanLabOpenSideBenchmark`, with bundle ID
`com.example.fanlab.opensidebenchmark`. It does not modify or link production Fan
Lab sources. Its simple joints-and-bat renderer measures first presentation in
this benchmark, not the production replay UI or genuine bone-mesh rendering cost.
The production app's Apple Vision and November 9 bat models remain separate.

The generator requires the private, extracted `AppleHitting` package. It verifies
**every** entry in its `SHA256SUMS`, rejects traversal, duplicate entries and
symlink members, and verifies copied resources again. All selected package files
must be listed. The checksum manifest identifies package bytes; it is not an
independent signature or certification of the models.

## Generate

From the repository root, with Python 3.9+ and Xcode installed:

```sh
python3 Benchmarks/OpenSide/generate_project.py \
  --package-root /absolute/private/path/AppleHitting \
  --side R
```

For postcapture video processing, provide an original source video:

```sh
python3 Benchmarks/OpenSide/generate_project.py \
  --package-root /absolute/private/path/AppleHitting \
  --video /absolute/private/path/swing.mov \
  --side L
```

`--side` accepts `R` or `L` and defaults to `R`. The video is copied byte-for-byte
as `benchmark.mov`; changing the filename does not transcode it. Supply a video
format AVFoundation can decode, with sufficient frames for the selected count.
The generator does not download footage or models.

Generated files live in the existing gitignored `build-openside/` directory.
Rerun the generator after changing benchmark Swift sources: it takes a source
snapshot so the recorded hashes match the built code. All `*.swift` files beside
the generator are included, along with the package's `Integration/*.swift` and
`Redshift/Integration/{HittingEndpoints,PhoneSwingGrid}.swift`. Do not place
unrelated Swift programs in this directory.

The four `.mlpackage` files enter the Xcode sources build phase and compile for
the selected SDK. Supplied `.mlmodelc` directories are verified as package members
but are **not** bundled. At runtime, these resources are at the bundle root:

- `R2Hitter.mlmodelc`, `RTMPoseL.mlmodelc`, `R2Bat.mlmodelc`, `RedshiftSwingPhone.mlmodelc`
- `scaler.json`, `schema.json`, `RELEASE.json`, `SHA256SUMS`, `benchmark-config.json`
- `field/` containing the package’s private field inputs and reference arrays
- `benchmark.mov` when `--video` was supplied

Use the adapter's explicit model/scaler/schema URL initializer. Its convenience
`packageRoot` initializer assumes the vendor directory hierarchy, which differs
from the compiled app bundle.

`benchmark-config.json` records `packageRelease`, `packageManifestSHA256`,
`videoName` (null without a video), and `battingSide`, plus the release metadata,
all package file checksums, source snapshot checksums and optional video SHA-256.
`packageManifestSHA256` is the digest of `SHA256SUMS`; the separate
`packageReleaseSHA256` identifies `RELEASE.json`.

## Build

The shared scheme and all actions use **Release** with optimization. Unsigned
generic builds check compilation without installing or running anything:

```sh
xcodebuild -project build-openside/FanLabOpenSideBenchmark.xcodeproj \
  -scheme FanLabOpenSideBenchmark -configuration Release \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath build-openside/DerivedData-simulator \
  CODE_SIGNING_ALLOWED=NO build

xcodebuild -project build-openside/FanLabOpenSideBenchmark.xcodeproj \
  -scheme FanLabOpenSideBenchmark -configuration Release \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build-openside/DerivedData-device \
  CODE_SIGNING_ALLOWED=NO build
```

Device installation requires normal local signing configuration. No team ID,
provisioning profile, device identifier or signing credential is generated or
stored in these sources. Open the generated project in Xcode to configure a
local signing team when a physical-device run is authorized.

## Run and interpret

Choose 60 or 120 frames in the app for video/camera measurements. The supported
launch-argument contract is `-benchmark MODE -frames COUNT`, with each flag and
value a separate argument. Modes are `fixture-1`, `fixture-2`, `video`, and
`camera`. For example, configure Xcode's Run arguments as:

```text
-benchmark video -frames 120 -runs 2
```

- **Video:** processes already captured video. This measures postcapture work,
  not live camera acquisition time. Preserve and report the actual decoded PTS;
  frame count alone does not establish clip duration or a 60 Hz camera rate.
- **Camera:** measures the separately identified live acquisition and processing
  path. Camera permission is required. The app requests 60 Hz; measured delivered
  PTS, dropped frames and recording completion determine what actually happened.
  This narrow harness requires landscape with the **top of the phone to your
  left**, verified continuously using gravity. Other orientations fail the run.
  It selects the largest rear wide-camera format up to 4K that supports 60 Hz.
  Exposure remains automatic; this is not a shutter/accuracy comparison. Model
  constructor loading happens before the countdown. Timing starts at entry to
  the final accepted frame's delegate callback, before its writer append, and
  includes file finalization, all decoding/tracking, full-grid reconstruction,
  scene construction and presentation. This is frame delivery time, not the
  sensor's exposure-end timestamp. Any frame gap/drop fails the run.
- **Fixtures:** use the first two `*.input.json` files in `field/` in filename
  order. Each uses the full sequence, batting side, and timestamps. These
  modes exercise isolated 2D-to-3D reconstruction/parity; they do not exercise
  the camera, video decoding or the hitter/body/bat detectors. They are not
  60/120-frame end-to-end timing results. Without launch arguments, choose the
  desired mode using the app's buttons. `-runs 2` repeats a mode in the same
  process; the first run actually performs inference before the second starts.

The supplied reconstruction adapter loads the fourth model in `finish()`. Keep
that stock cost visible rather than silently describing it as a warmed model.
Report device/OS, build optimization, cold/warm state, package/config hashes,
actual source count/PTS span, and each measured stage with its timing results.
Simulator/macOS results do not establish physical iPhone latency or peak memory.
File sharing is enabled for extracting local measurement artifacts.

The physical-device endpoint uses `MTLDrawable.addPresentedHandler` and a positive
`presentedTime`, while the complete replay and scrubber are mounted in an active
window. The first body/bat pose is held until that callback. Backgrounding the
app invalidates the visible-time result. See Apple's
[presentation timestamp documentation](https://developer.apple.com/documentation/metal/mtldrawable/presentedtime).
The Simulator SDK omits that API: its callback is GPU command completion, the
report marks `visibleMeasurementValid: false`, and no
`input_to_first_visible_3d_seconds` value is emitted. A screenshot can verify
rendering visually but cannot supply a physical-device presentation time.
`input_to_first_render_submission_seconds` is a CPU marker immediately after
encoding and before command-buffer commit; it is not a GPU execution timestamp.

Reports are written to `Documents/OpenSide/<run UUID>.json`, with `latest.json`
and `latest-motion.json` convenience copies. Copy these from the app container
using Xcode's Devices window or `xcrun devicectl device copy from`. Reports include
source/model/code hashes, input PTS span, stage timings and thermal state. The
first run is labeled `first-prediction`; subsequent full-video/camera runs reuse
detectors, while the stock Redshift model still reloads on every swing.

Compare a fixture's `latest-motion.json` with the vendor checker, using a Python
environment with NumPy. Use the selected input’s filename stem without
`.input.json` as `FIXTURE_NAME`:

```sh
python /absolute/private/path/AppleHitting/Redshift/Validation/check_field.py \
  "$FIXTURE_NAME" /absolute/private/path/latest-motion.json
```

The shipped app currently starts its processing clock after movie completion
and routes readiness through both video and scene gates. Those values are not
the same measurement as this harness's last-delivered-frame boundary. This
benchmark does not inject candidate observations into production's legacy
2D/3D adapters, which have different model identity and input-grid contracts.

This benchmark does not promote the package into Fan Lab. Do not commit or push
the generated project directory, private package, footage, field examples,
measurement artifacts containing private data, or signing material.
