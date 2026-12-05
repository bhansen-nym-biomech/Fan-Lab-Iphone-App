# Open-side iPhone benchmark

For the separately packaged MetsMocap beta and release instructions, see the
[TestFlight guide](TESTFLIGHT.md).

This is a standalone measurement app, `FanLabOpenSideBenchmark`, with bundle ID
`com.example.fanlab.opensidebenchmark`. It does not modify or link production Fan
Lab sources. Replay timing ends at the first presented drawable of the selected
benchmark rig. Each report identifies the rig that appeared.
The production app's Apple Vision and November 9 bat models remain separate.

The generator requires the private, extracted `AppleHitting` package. It verifies
**every** entry in its `SHA256SUMS`, rejects traversal, duplicate entries and
symlink members, and verifies copied resources again. All selected package files
must be listed. The checksum manifest identifies package bytes; it is not an
independent signature or certification of the models.

## Favorite-player challenge

In landscape, tap the trophy to open **Leaderboards** and pick a Met. In his bio, **Study 3D Swing** opens his Mets Man replay with orbit, a scrubber and an A–B loop. Choose which swing to study when a switch-hitter has two references.

**Try to Match** opens Capture with that Met as the target. Each Met has one global leaderboard for the current scoring model. A player’s best qualifying camera challenge sets their rank. An ordinary capture with no target still runs the closest-Met reveal.

The challenge result opens paused against the chosen Met. Scrub, switch between side by side and overlay, or compare with the closest Met overall. **Try again** keeps the target selected. Reopen a scored attempt from Library to return to its comparison. To open directly on the roster in a simulator build with matching assets, launch with `-leaderboards`.

On **Capture**, tap the player name or **Who’s up?** to switch hitters or add a nickname. Choose **Left**, **Right**, or **Switch** when adding a player. Capture uses that profile’s batting side. Switch hitters can choose LHH or RHH for the take. Hold the phone in either landscape orientation.

Camera captures sync to private Mets storage. Successful reconstructions also sync their tracked frames, solved motion and match data. The leaderboard shows nicknames and best scores. [Automatic capture sync](CaptureStorage/Sync/README.md) · [Leaderboard service](CompetitionStorage/README.md)

For interactive simulator QA, generate a simulator preview with the sample catalog and launch the app with `-simulate-camera auto -leaderboards`. **Start countdown** runs a saved clip through the camera capture pipeline. This stand-in camera is compiled only for Simulator. The navigation destinations are Capture, Library and Leaderboards.

## Generate

The default serial pipeline uses the seven-channel bat model for score, tip and knob. It refreshes hitter localization every third frame and uses the mixed-precision RTMPose-L body model. Follow the [model staging instructions](TESTFLIGHT.md#prepare-the-archive) before generating the project. To reproduce the earlier full-rate, FP32 body configuration, pass `--hitter-locator-stride 1 --fp32-body`.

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

### Simulator and benchmark samples

Pass `--samples /path/to/local/sample-directory` to bundle clips for the simulated camera or the `-sample CLIP_ID` benchmark.
The directory contains the original clips and a `Samples.json` array. Each record
includes `id`, `title`, `group`, `side` (L/R), `file`, `frames`, `fps`,
`durationSeconds`, `startFrame`, `frameCount`, and `sha256`. The generator
verifies the bundled media against these hashes and records the manifest hash.
`frames` records the encoded count and `frameCount` the number presented in the
movie's playback interval. Some exports carry an extra sample at the exact end
timestamp. The saved-clip benchmark reads the clip to completion and reconstructs its displayable
frames at their original timestamps.

### Record a swing

The interactive Capture screen records at
up to 1080p and requests 60 fps. Before the countdown, a preview frame supplies
the format for the H.264 writer. Recording starts at the swing cue. The app
copies each incoming image into a bounded buffer pool and sends the image and
its original presentation timestamp to the encoder on a separate queue. This
lets it absorb a brief encoder stall during the take.
If the camera skips a frame or the pool fills, recording continues until it has
written the selected 60 or 120 frames. Playback and reconstruction use their
actual timestamps, including any gaps.
Open Side opens on Capture. Select the hitter, hold the phone in either landscape
orientation, and tap **Start countdown** in the bottom-right corner. Keep that
orientation through the take. The settings gear sits next to the countdown.
Use the gear to choose a shutter limit and brightness target while watching
the live shutter speed and ISO. Interactive recording defaults to a 1/1000 s
maximum, automatic ISO and −0.5 EV. Choose 1/500, 1/1000, 1/1500 or 1/2000.
With a specific shutter, picking a supported fixed ISO locks both values.
Automatic ISO uses the brightness target. Select **Auto** shutter and **0 EV**
for the original metering. The settings are saved on this device.
After 3–2–1, **SWING!** appears in the preview when the first frame enters the recording.
On supported iPhones, the rear camera light flashes twice at the start and once after the final frame.
The banner stays on screen through the take. Tap the speaker to change countdown audio or
tap **Cancel** during the countdown to return to setup.
The camera receipt includes the requested settings, effective limit and sampled
shutter and ISO measurements alongside frame drops and bat-tip detections.
The navigation opens **Capture**, **Library**, or **Leaderboards**. The gear also
holds Swing Match and the 60/120-frame choice. After a recording finishes,
a still from the middle of that clip shows the Scoreboard's
orange sweep while the tracker reports frames processed. The heading changes
when 3D reconstruction starts and again when the replay is being prepared.
Reduce Motion keeps the still and progress information visible without the sweep.
Saved-video measurements begin when processing starts. Camera mode measures from
delivery of the final captured frame.

On the iPhone 13 Pro Max, the stock Redshift CPU/GPU configuration aborted during the
first saved-swing prediction in Metal's dynamic tensor allocation. Build this local
phone variant with `--redshift-cpu-only`. This selects CPU for the reconstruction
adapter. The weights, hitter detector, RTMPose-L and bat tracker retain the package
configuration. Each report's build provenance records the Redshift compute units and
the digest of the adapter actually compiled.

### 3D replay

Pass `--rigs /path/to/ReplayRigs` to include the checked Mets Man and anatomical
skeleton resources. The generator verifies their SHA256SUMS before bundling them.
In replay, select **Mets Man**, **Skeleton** or **Joints** on the same timeline.
Drag the scene to orbit, pinch to zoom, or tap **Reset view** to restore the
starting camera. Each reconstructed swing gets one bat length, the median
valid 3D knob-to-tip distance in Redshift's body-size units. Each frame keeps
the reconstructed knob and bat direction. The app places the tip at that
trial length and enforces it between frames during playback and scrubbing.
Previously saved swings get the same correction when reopened. Swing Match
uses the model's original embedding and gives each reference its own length.
The timing report records this step as `bat_length_constraint_seconds`.

The replay uses the Swing Match reel’s studio backdrop and lighting. Mets Man
uses tag blue and the anatomical skeleton uses silver. Both use the original
Skyline bat mesh in their body color. Its knob and barrel end follow the
fixed-length endpoints on every frame. The navy backdrop uses the
halftone sampled from a clear patch at nine seconds in the 4K reel. It is
supplied by the private asset pack or with `--studio-image`. The starting view includes the circular
platform under the hitter’s stance, stride and finish. Dragging orbits around
a fixed pivot, and pinching changes magnification. Switching rigs keeps the
selected time and camera angle.

After processing an ordinary camera capture, the app plays the source
video fullscreen at half speed with the tracked body and bat drawn over it.
It then plays the reconstructed swing at quarter speed with the video in a
synchronized inset. Both stages have pause and advance controls. With **Swing
Match** enabled, matching follows the solo 3D pass. **Open last swing** in the
top-right menu opens a saved reconstruction directly in 3D.

**Library** lists the processed swings on this iPhone by capture time. Reopening
a swing restores its tracked video, synchronized 3D replay and matching
embedding from local storage. Each completed camera recording has a persistent
original even if reconstruction fails. Legacy Film Room swings reference
their bundled source by ID and checksum. On upgrade, the last compatible
reconstruction from an earlier build appears as a 3D-only replay.

Every finalized camera take queues its original movie and capture metadata for
private storage. A successful solve adds 2D tracking, 3D motion and match stats.
A failed solve adds its failure report. Queued uploads retry after reconnecting.
Open **Library → Sync status** to check progress. The simulator preview uses
developer-provisioned access through the local relay. See the [sync guide](CaptureStorage/Sync/README.md) for setup and the physical-device requirements.

The app compares the swing’s whole-motion vector against 15 batting-side
averages for 14 players in the November 10 Mets roster library. It displays the
winning similarity as a rounded percentage. Both the query and references use
Redshift checkpoint 28,720. Reference poses and portraits are bundled for
offline use. The overlay aligns peak bat-tip speed and the rear ankles at the
first shared frame. When batting sides differ, the overlay labels the mirrored
reference.

In the comparison, your username appears on the left. The matched player’s
portrait, name and match percentage appear on the right. Set your local name
from **… → Edit username**. An empty profile displays **You**. The Mets logo
sits between the two names. Thin progress bars at the top follow matching,
the reveal, the side-by-side preview, the overlay preview and the final
comparison. **Back** steps through these stages and returns to your solo 3D
swing from the first stage.
Drag the hitters to orbit and pinch to zoom. Tap the scene to show or hide the
bottom playback controls. The scrubber seeks both swings together.
The comparison plays side by side, shows one aligned overlay pass and settles
with your swing on the left and the matched swing on the right. Tap **3D
overlay** on the center divider to align the swings or **Side by side** in
the lower left to split them again. **Complete** appears in the lower right
after one full pass of the final split. For a camera take, it opens live Capture
ready for the next countdown. From Library it returns to the saved swings.
Switching back to the split before that first pass finishes restarts it.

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
  Hold the phone in either landscape orientation and maintain that orientation
  throughout the recording. The harness checks orientation using gravity.
  An explicit `-benchmark camera` run selects the largest rear wide-camera
  format up to 4K that supports 60 Hz.
  Exposure remains automatic; this is not a shutter/accuracy comparison. Model
  constructor loading happens before the countdown. Timing starts at entry to
  the final accepted frame's delegate callback, before its writer append, and
  includes file finalization, all decoding/tracking, full-grid reconstruction,
  scene construction and presentation. This is frame delivery time, not the
  sensor's exposure-end timestamp. A frame gap or drop invalidates the
  explicit camera benchmark.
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

### Profiling clip processing

Add `--profile-inference` to the project generator with the same models,
compute units and assets as the release being measured. The generator verifies
the private package, inserts timers in its build-local Swift adapter copies,
and records the resulting source hashes. Run a bundled benchmark clip with
`-sample CLIP_ID -runs 4` to collect one first prediction and three repeats in
one app process. See the [interactive performance history](PERFORMANCE.html)
and its [baseline and update instructions](PERFORMANCE.md).

The completed clip receipt records `metrics.inference_profile_version = 1`.
For each of `hitter`, `body`, `bat` and `redshift`, `*_inference_seconds`
sums the wall time inside the synchronous Core ML prediction calls.
`*_inference_calls` counts actual invocations. The `*_inference_p50_ms` and
`*_inference_p95_ms` values interpolate the sorted call durations within that
clip. A frame without a selected hitter skips the body prediction.

* `hitter_processing_seconds` and `bat_processing_seconds` include each
  detector's image tensor, feature provider, prediction, output head and
  decoding. Hitter localization is separate from body pose estimation.
* `body_processing_seconds` covers the RTMPose crop, prediction and extraction
  of 17 joints. Selection of the 12 Redshift joints happens in the enclosing
  tracking stage.
* `redshift_processing_seconds` covers the model adapter's input validation,
  scaling and packing, model load, prediction, and unpacking into original-side
  motion and the embedding. `redshift_model_load_seconds` and prediction are
  included in this total. The 240 Hz grid and fixed bat length have separate
  timers, `grid_resample_seconds` and `bat_length_constraint_seconds`.
* `reader_next_buffer_seconds` sums time waiting for decoded video buffers;
  `upright_render_seconds` times the Core Image upright-frame render.

Processing totals include their corresponding prediction times. Compare these
columns separately. For a bundled benchmark clip, `clip_to_reconstruction_seconds` starts at
video worker entry before detector construction, and ends with validated 3D
motion. `sample_playback_end_to_reconstruction_seconds` also includes dispatch
after the preview ends. For camera swings, the clip-ready metric starts at file
finalization. The earlier `input_to_reconstruction_seconds` starts at the last
camera frame or, for a saved video, after loading the detectors.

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
For the fullscreen sequence, the input-to-visible-3D interval includes the 2D
replay. The physical-device report also gives `replay_3d_open_to_first_visible_seconds`
from the moment the 3D screen opens.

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
