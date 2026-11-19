# Body and bat motion — iOS development handoff

Use this bundle to integrate **13 observed 2D points → 26 body joints plus Knob/Top bat endpoints and raw bases**. The model compresses a whole swing into one 512-value embedding. Checkpoint **199624**, SHA-256 `aa1dddf17da92464eccfa198abbc49fe06b750a5929a1d9d7f6dffdd5ae2b74e`. `metadata.json` identifies selection and run completion; `coreml-parity.json` and `swift-parity.json` identify exactly what executed. A prototype marked `prototype_not_delivery` is not a delivery model.

The final model is selected by the lowest equal-weight clean/fixed-corruption standard-camera objective across **all 200 development swings**, not by the newest step or its appearance. **The reserved 20 hitters / 200 swings were not opened or evaluated.** No final-test result is claimed. Synthetic development performance and software parity do not establish real-phone accuracy. This bundle has no training data, private video, optimizer, YOLO weights, or phone app. Keep the previous 12-point/body-only bundle separate: its interface and weights are incompatible.

## Integration contract

| Item | Exact interface |
| --- | --- |
| Input observations | `xy [T,13,2]`, normalized image x-right/y-down; `valid [T,13]` binary availability |
| Point order | L/R shoulder, L/R elbow, L/R wrist, L/R hip, L/R knee, L/R ankle, bat tip (`Top`) |
| Pose IDs | MediaPipe 11,12,13,14,15,16,23,24,25,26,27,28; point 13 comes from the caller's bat-tip detector |
| Timing | Actual strictly increasing presentation timestamps; subtract first timestamp, preserving elapsed seconds |
| Model input | `x [1,T,39]`: 26 standardized xy channels, then 13 binary availability bits; `time [1,T]`; `frame [1,T]` (1 real, 0 padding) |
| Query | `query_time [1,Q]`: increasing elapsed seconds within observed window |
| Model output | `physical_y [1,Q,336]`, already inverse-scaled; `embedding_512 [1,512]` |
| Bounds | Core ML export declares `2≤T≤2304`, `1≤Q≤2304`; representative short/long/masked/padded cases in receipts |
| Deployment | iOS 18+ ML Program, float32; use `.cpuAndGPU` or `.cpuOnly` as tested on macOS; Neural Engine not validated |

No head, toes, fingers, 3D values, velocity, player identity or physical camera calibration parameters enter the model. A switch hitter's **side is per swing**. Supply coordinates after applying the same rotation/crop/letterboxing transform as the image dimensions. Do not mix original-image points with cropped-image dimensions. Video timestamps and bat-tip detections must be aligned with the body observations.

## Exact preprocessing

Use `preprocess.py` or the matching `HittingBatMotion.swift`; do not estimate a second normalization. For original `L`, swap the six bilateral body pairs and reflect all 13 x coordinates as `1−x`; **bat tip stays point 13**. Scale x by image width/height so both axes use image-height units. Fit the fixed clip normalization from body points only: require at least one frame where both shoulders, hips, knees and ankles are available. The origin is the first supported frame's hip midpoint; the scale is the median across supported frames of shoulder-to-hip midpoint distance plus mean left/right hip–knee–ankle chain length. The bat never influences origin or scale.

Normalize every available body/tip coordinate with that origin and scale, flatten to 26 channels and apply `scaler.json`'s `x_mean/x_std`. Set unavailable standardized xy to zero, then append availability bits. Availability is a caller decision; detector visibility/presence/confidence scores are **not** input channels and no threshold is calibrated. Nonfinite coordinates become unavailable; mark out-of-frame detections unavailable. Missing bat tip is supported as zero standardized tip xy plus bit 0, even for the full clip; predictions remain estimates and may degrade. Missing joints do not make a frame padding. Reject empty/degenerate normalization or invalid timestamps, and reject overlong clips instead of silently truncating or splitting them.

The supplied adapters enforce those checks. If calling Core ML directly, enforce them before prediction: the traced graph does not contain Python exceptions, and an all-zero frame mask is invalid. Keep at least two real observations; pad only at the end with zero x/time and frame 0 when padding is needed. Query rows need no padding and must remain within the real observed interval.

Training labels used 300-Hz CBMA resampled onto the retained 240-Hz grid (positions filtered/interpolated; raw exported bases preserved under the source contract). Phone inputs should retain actual 30/60/120-fps timestamps. Asking for 240-Hz output only samples the decoder more densely; it does not restore unobserved motion. Variable phone cadence, dropped frames and detector domain shift remain unvalidated.

## Run Python or Swift

Install `requirements-reference.txt` in an isolated environment, then from this directory:

```sh
python reference.py --bundle . --input fixtures/right-input.json --output prediction.json
python validate_bundle.py --bundle .
```

The NPZ expected fixtures contain canonical `physical_y` and `embedding_512`. `reference.py` also returns original-side body/bat outputs when `restore_original_side` is true. Synthetic fixtures cover R/L, missing arm, missing tip, two observations and a 576-observation/2301-query long clip; they are software checks, not baseball accuracy examples.

Add `HittingBatMotion.mlpackage`, `scaler.json`, `schema.json` and `HittingBatMotion.swift` to the app target. Xcode compiles the model to `.mlmodelc`. Call:

```swift
let result = try HittingBatMotion.predict(
    compiledModelURL: modelURL, scalerURL: scalerURL,
    xy: detectedXY, valid: available, timestamps: presentationTimes,
    queryElapsed: queryTimes, imageWidth: width, imageHeight: height,
    battingSide: swingSide, restoreOriginalSide: true,
    oppositeIndices: jointOpposites // schema.output.opposite_indices
)
// positions [Q,26,3], bases [Q,26,3,3],
// batPositions [Q,2,3], batBases [Q,2,3,3], embedding [512], flattened arrays.
```

`SwiftSmoke.swift` is a runnable macOS harness: compile it together with `HittingBatMotion.swift`, then pass compiled-model path, scaler path, fixture JSON path and output JSON path. `validate_bundle.py --bundle . --coreml --swift` executes this with the conversion dependencies, compares all six fixtures to PyTorch and records the results. Conversion is reproducible with `python export_coreml.py --bundle . --output HittingBatMotion.mlpackage --flexible` into a new bundle directory. The reference and conversion dependency sets use different tested PyTorch/NumPy versions; parity receipts record the executing versions.

## Interpret and restore outputs

For every frame the flat channel slices (end exclusive) are:

- `0:78`: body positions, 26 × xyz.
- `78:312`: body raw bases, 26 × 3 × 3, row-major.
- `312:318`: Knob then Top xyz.
- `318:336`: Knob then Top raw bases, row-major.

`schema.json` gives the exact 26-body-joint order. Positions use body-size-normalized units in the canonical right-handed field frame: x toward first base, y toward pitcher, z up, initial source hip origin. These are **not meters recovered from video**. The source's physical body size established target units; no ground-truth 3D scale is required or provided at inference. Knob/Top define the complete endpoint segment; no measured barrel radius/profile is supplied.

The model emits no calibrated output confidence or validity flag. Input masks identify unavailable observations; they do not certify the corresponding reconstructed output.

To restore original `L`, reorder body joints by `opposite_indices`, reflect positions with diagonal `(-1,1,1)`, and reflect bases on both world and local axes (`M × basis × M`). Apply the same mirrors to bat positions/bases **without swapping Knob and Top**. The Python and Swift paths implement this. Raw bases can contain scale/shear; do not interpret coefficient RMSE as degrees, treat them as SO(3), or silently normalize/orthogonalize them. A 2D tip and body pose do not uniquely establish bat axial roll.

## Deployment limits and acceptance

The attention encoder consumes the **whole sequence, including future frames**, before emitting the embedding. This is not causal/streaming swing tracking. The timestamp-query decoder is pointwise, but the embedding still requires the full window. The convenience Swift function loads the model per call; an app should retain a loaded model after confirming equivalent preprocessing and results. macOS timings in the receipts are not iPhone latency estimates.

No actual iPhone execution, memory/thermal measurement, Neural Engine acceptance, real-detector accuracy, or final reserved-test evaluation was performed. Measure load/latency/memory/thermal behavior on the intended phone across real clip lengths; verify coordinate transforms, side and missingness using the supplied fixtures before evaluating real video. YOLO integration must supply a synchronized tip point; its error distribution has not yet been measured. Avoid clinical or diagnostic claims.

`checksums.sha256` verifies the final package's bytes. `metadata.json` keeps provenance and development selection; parity receipts keep software acceptance separate from model accuracy.
