# Hitting motion model — iOS developer handoff

**Checkpoint:** step 134417, SHA-256 `6b11df3a7272dddafdb6673ee5d24e444d4900bdad626088f496a770e8ad7885`. This is the best checkpoint from a Metal run **intentionally stopped early at the user's request**, selected by the full 200-swing standard-camera development objective (position + basis + weighted velocity). The stopped step and full resumable optimizer/RNG checkpoint remain in the local run archive; this shareable bundle contains inference-only weights. Training arrays, private videos and athlete examples are absent. `metadata.json` has the selection rule, stopped step and evaluation means. The Core ML package targets **iOS 18+** and has been checked on macOS with CPU and CPU+GPU; actual iPhone runtime and real-video accuracy remain to be measured.

## What it does

The model reads one complete swing as twelve 2D body landmarks, twelve availability bits and elapsed timestamps. Two temporal attention blocks pool the sequence into one **512-value embedding**. A pointwise decoder queries that embedding at requested times and returns 26 body joint centers and 26 raw 3×3 orientation-basis coefficient arrays. The input has **no 3D positions or velocity channels**; velocity affected the training loss only.

## Files

| File | Use |
| --- | --- |
| `HittingMotion.mlpackage/` | Core ML model, bounded variable input/output lengths, float32, iOS 18+ |
| `HittingMotionExample.swift` | Typechecked Swift Core ML loading, exact 2D preparation and output unpacking |
| `model-weights.pt`, `model.py`, `benchmark_model.py` | Inference-only PyTorch reference graph and weights |
| `reference.py`, `preprocess.py` | Runnable Python CPU inference and exact 2D/side transforms |
| `schema.json`, `scaler.json`, `metadata.json` | Machine-readable names, shapes, transforms, scalers and checkpoint provenance |
| `example-input.json`, `example-expected.json` | Synthetic 60-fps interface fixture and expected Python output; no athlete data |
| `coreml-parity.json`, `swift-parity.json`, `checksums.sha256` | macOS conversion/Swift parity and package file digests |

## Pass a swing

Supply a **whole swing window**. This model does not find swing boundaries. The original training windows are processed CBMA swings projected through nine clean synthetic cameras; no matched real-phone detector input has been validated. Keep the actual image presentation timestamps and camera crop/dimensions that produced the landmarks.

`example-input.json` is the JSON contract for `reference.py`:

```json
{
  "video": {"width": 1280, "height": 720},
  "batting_side": "R",
  "time_seconds": [12.300, 12.317],
  "query_time_seconds": [0.000, 0.004167],
  "xy": ["T frames × 12 points × [x,y]"],
  "valid": ["T frames × 12 booleans"]
}
```

The abbreviated array strings above are explanatory; run the complete fixture. `xy` is `float32 [T,12,2]` in normalized **image** coordinates (`x` right, `y` down, nominally 0–1). `valid` is `bool [T,12]`, a binary **available/unavailable** decision from the caller. MediaPipe visibility and presence scores are *not* model channels, and no score threshold has been calibrated here. Mark absent, out-of-frame or nonfinite landmarks false; their coordinates become zero only after normalization and scaling. Keep a frame with missing joints in the sequence; the separate frame mask is for padding, not joint availability. At least one frame must have both shoulders, hips, knees and ankles available for the fixed per-clip 2D normalization. Reject an empty or degenerate clip.

Joint order (the MediaPipe Pose IDs in parentheses): **left shoulder (11), right shoulder (12), left elbow (13), right elbow (14), left wrist (15), right wrist (16), left hip (23), right hip (24), left knee (25), right knee (26), left ankle (27), right ankle (28)**. No head, toe, bat, hand/finger, player ID, camera parameter or 3D target enters the model. `batting_side` is **per swing** (`L` or `R`), including switch hitters. For `L`, swap each bilateral pair and reflect image x as `1−x` before normalization; that declared mirrored open-side camera adapter has not been validated against real video.

`time_seconds` has one strictly increasing actual presentation timestamp per supplied frame. Subtract the first timestamp; never stretch the sequence to an arbitrary duration. The training targets were resampled from **300 Hz CBMA** to a **240 Hz target grid**. Those rates do not imply that a phone records at either rate. Keep phone 30/60/120-fps detector observations at their actual timestamps. `query_time_seconds` is an independent, strictly increasing vector of elapsed seconds within the observed window; a 240-Hz query grid requests dense outputs but cannot recover detail absent from low-rate input. The model has not been calibrated for variable phone cadence or detector errors. Do not interpolate missing points as if observed.

### Exact preparation

1. Apply the per-swing side swap/reflection above. Multiply normalized image **x** by `imageWidth/imageHeight`, so both axes use image-height units.
2. Find frames where both shoulders, hips, knees and ankles are available. Set origin to the **first such frame's hip midpoint**. Set one clip scale to the median, over those frames, of `shoulder-midpoint↔hip-midpoint distance + mean(left/right hip→knee→ankle chain length)`. This uses 2D only.
3. For each available joint, compute `(image-height point − origin) / scale`; set unavailable x/y to zero. Flatten 12 points to 24 channels. Standardize each valid channel with `scaler.json`'s `x_mean` and `x_std`, then append the twelve 0/1 availability bits. Model `x` is `float32 [1,T,36]`; `time` is `float32 [1,T]` elapsed seconds. The `frame` tensor is `float32 [1,T]` with 1 for real frames and 0 for padding. The flexible Core ML model needs no padding for accepted lengths. `query_time` is `float32 [1,Q]` elapsed seconds.

Python and Swift implementations in this bundle apply those steps. The portable Python transform was checked against the frozen training code, including left-side reflection. There is no hidden 3D ground-truth normalization input at inference time. The output still has **body-size normalized units**, not recovered meters: the source 3D training labels used their own physical body-scale and initial hip origin, which cannot be inferred as absolute meters from one 2D view.

## Run inference

Python smoke check (CPU, from this folder):

```sh
python3 -m venv .venv
.venv/bin/python -m pip install -r requirements-reference.txt
.venv/bin/python reference.py --bundle . --input example-input.json --output prediction.json
```

The output contains `time_seconds`, `positions_body_units [Q,26,3]`, `basis_coefficients [Q,26,3,3]` and `embedding_512 [512]`. Compare with `example-expected.json` using the source checkpoint and the same Python dependencies. `reference.py` also accepts `"restore_original_side": true` to return reflected positions and bases for an `L` swing.

For iOS, add `HittingMotion.mlpackage` to the Xcode target with `scaler.json` and `HittingMotionExample.swift`. Xcode compiles the package into the app's `.mlmodelc` resource. Pass the compiled model URL, scaler URL, per-frame xy/valid/timestamps, actual image dimensions, per-swing side and desired elapsed query times to `HittingMotionExample.predict(...)`. The example requests `.cpuAndGPU` because macOS conversion parity passed there; do not assume Neural Engine execution. An app call looks like:

```swift
let result = try HittingMotionExample.predict(
    compiledModelURL: Bundle.main.url(forResource: "HittingMotion", withExtension: "mlmodelc")!,
    scalerURL: Bundle.main.url(forResource: "scaler", withExtension: "json")!,
    xy: detectedXY, valid: detectedAvailability, timestamps: presentationTimes,
    queryElapsed: queryTimes, imageWidth: frameWidth, imageHeight: frameHeight,
    battingSide: swingSide
)
// result.positions [Q,26,3], result.bases [Q,26,3,3], result.embedding [512].
```

The Core ML program accepts `2≤T≤2304` and `1≤Q≤2304`. On this Mac, direct variable shapes of **121/481** and **576/2301** input/output frames passed CPU and CPU+GPU parity. These are supported shape bounds, not a claim of acceptable latency or memory at every point on an iPhone. Reject longer clips or queries until a new export is validated; do not silently truncate or split a swing. Query times must stay within the observed window.

## Read the output

`physical_y` is `float32 [1,Q,312]`, already inverse-scaled by the Core ML graph. For each frame, values **0–77** are 26×3 positions; values **78–311** are 26×3×3 row-major basis coefficients. `embedding_512` is `float32 [1,512]`. `schema.json` has the full indexed 26-joint order. The frame is canonical right-handed **field x toward first base, y toward pitcher, z up**, with initial hips at source origin and a body-size-normalized length scale. For original `L` side, reorder joints with `opposite_indices` and apply world and local diagonal `(-1,1,1)` mirrors as specified in `schema.json`; the Python reference has the exact operation. Do not treat basis coefficients as quaternions or assume they are orthonormal rotations. Do not silently orthogonalize them.

## Validation and limits

The final package's `coreml-parity.json` records exact macOS CPU/CPU+GPU differences against PyTorch on nonidentifying short and long fixtures, plus local desktop latency. `swift-parity.json` checks the actual Swift preparation and Core ML call against PyTorch on macOS. No iPhone execution was available. On device, measure load time, peak memory, latency and thermal behavior at representative clip lengths; verify 2D preparation and output parity; then test aligned, calibrated real open-side video/CBMA pairs before using reconstructed motion for baseball assessment. The twenty original development clips were tracked for **visual detector inspection only**, without calibrated camera or video-to-CBMA timing residuals. Clean synthetic development errors and local conversion parity do not establish real-video reconstruction accuracy.

Model provenance: 320 training hitters / 3,200 swings, nine clean synthetic views; 20 development hitters / 200 swings. Best full-development standard-camera position error **0.045058 body units**, basis coefficient RMSE **0.135108**, velocity error **0.357134 body units/s**. The reserved group remained unopened. See `metadata.json` for full means and immutable hashes.
