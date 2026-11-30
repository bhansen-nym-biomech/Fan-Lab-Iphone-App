# MetsMocap iPhone performance history

Open the [interactive performance report](PERFORMANCE.html) to select a measured step and clip, compare stage timings, and review the optimization history. This Markdown file records the original baseline and measurement method.

## Version 1.0 · November 30, 2026

On the 150-frame Bruin swing, the median repeat took **18.33 s** after clip playback finished. Bat tracking used **8.11 s**, body pose used **5.17 s**, and finding the hitter used **3.22 s**. Redshift took **0.19 s** to produce the 3D result. The bat stage accounted for **44%** of the repeat processing time on this clip.

### Comparing complete clips

The three profiled clips produced 12 complete receipts. An additional four runs used the original build as a control. First-run values are single observations. Repeat values are the median and range of three subsequent runs in the same process.

| Clip | Source frames → 3D poses | First clip to motion | Repeat median | Repeat range |
|---|---:|---:|---:|---:|
| Bruin · 1080p | 150 → 597 | 18.70 s | 18.33 s | 16.64–18.76 s |
| Scout BP 006 · 720p | 81 → 641 | 9.63 s | 9.02 s | 8.94–9.03 s |
| Lab swing · 1080p | 120 → 477 | 14.04 s | 14.51 s | 13.42–15.48 s |

For each model, the first number is **prediction per call** and the second is **full processing per clip**. The two 2D models ran once per source frame on these clips. Redshift ran once per clip.

| Clip | 2D body | 2D bat | 3D Redshift |
|---|---:|---:|---:|
| Bruin · 1080p | 30.1 ms / 5.17 s | 45.3 ms / 8.11 s | 67.4 ms / 0.19 s |
| Scout BP 006 · 720p | 27.2 ms / 2.55 s | 41.9 ms / 4.11 s | 70.1 ms / 0.20 s |
| Lab swing · 1080p | 29.8 ms / 4.08 s | 45.1 ms / 6.43 s | 58.2 ms / 0.16 s |

Scout BP 006 produced more 3D poses than Bruin but took about half the time to process. It had 81 source frames for the 2D models to process, compared with 150 for Bruin. Clip resolution and phone temperature also differed.

The processing order was Bruin, Scout BP 006, then the lab swing. Their catalog video SHA-256 prefixes are `48d88986`, `34e4e2a8` and `e0399116`, respectively. The original-build control ran Bruin first. All 16 receipts recorded a complete foreground run and a valid render callback. Thermal states across the profiled runs ranged from nominal to serious.

### Where the 150-frame clip spends its time

Each row is a median across the three repeat runs. Prediction time per call is the total prediction time divided by actual calls in that run. The p95 is the median of the within-run 95th percentiles. Redshift predicts the entire trial in one call.

| Stage | Calls per clip | Prediction per call | Within-run p95 | Prediction total | Full processing |
|---|---:|---:|---:|---:|---:|
| Hitter localization | 150 | 14.8 ms | 16.7 ms | 2.22 s | 3.22 s |
| 2D body pose | 150 | 30.1 ms | 34.6 ms | 4.52 s | 5.17 s |
| 2D bat | 150 | 45.3 ms | 50.3 ms | 6.79 s | 8.11 s |
| 3D Redshift | 1 | 67.4 ms | — | 0.067 s | 0.192 s |

The median time outside these four stages was **1.63 s**. That includes video reading, orientation, shared pixel conversion, tracking bookkeeping and other pipeline work. The first Redshift model load took **286 ms** and repeat loads took **5 ms**. A repeat Redshift call handled all 597 output poses.

### Build 15 control

Both builds recorded the interval from detector-ready input to validated motion. First-run detector construction is shown separately because this clock starts after construction.

| App version and build | First detector construction | First Bruin after construction | Repeat median | Repeat range |
|---|---:|---:|---:|---:|
| 1.0 (15), original | 1.50 s | 21.89 s | 16.81 s | 16.76–16.82 s |
| 1.0 (16), profiled | 1.47 s | 17.23 s | 18.32 s | 16.64–18.76 s |

The control runs were nominal or fair. The profiled Bruin repeats ended in the serious thermal state. The two sessions cannot isolate the overhead of timing instrumentation.

The last Bruin result from each build matched exactly after JSON decoding across all 597 timestamps, joint positions, joint bases, bat endpoints and the 2,048-value embedding.

### Test conditions

- **Phone and build.** Physical iPhone 13 Pro Max, iOS 27.0.1, Low Power Mode off. Both builds used Xcode 26.6, iOS SDK 26.5 and Release optimization. Build 15 was the control. Build 16 added opt-in timers around the build 15 inference path. The source revisions were `6a0c8af` and `4060ba1`, respectively.
- **Models.** R2 hitter locator, RTMPose-L body, R2 bat and Redshift checkpoint 28,720. The locator and bat used Core ML’s default compute configuration, the body used CPU/GPU, and Redshift used CPU only. Both builds verified the same private package manifest, `533c402e5cd6fe5b64054233b84baebf3164c44f4b3f9d938d351ff40fc5c76c`.
- **Workload.** The app processed complete bundled Film Room videos on the phone. Each session began with a fresh app launch and processed one clip four times. The first run constructed the 2D models. Runs two through four reused them. Redshift instantiated its model once per clip in both conditions. “First” describes a process launch with an unknown OS model-cache state.
- **Primary clock.** Start when Film Room playback finishes. Stop when reconstruction, the fixed-length bat correction and output validation finish. Video playback before processing, the subsequent 2D/3D presentation, matching and export are outside this interval. These saved clips exercise decoding, orientation and tracking used by camera captures. Live capture and movie finalization require a separate measurement.
- **Model clocks.** Prediction is elapsed time inside synchronous Core ML `prediction(from:)`. Full processing includes that same call plus stage-specific input preparation and output handling. Hitter localization is timed separately from body pose. Redshift full processing includes scaling, packing, model load, prediction and unpacking. Grid resampling and rigid-bat correction are separate. All times are app-observed wall time.

### Repeat this benchmark

1. Use the package, clips, compute settings and Release configuration recorded above. Generate the project with `--profile-inference` in addition to the usual Film Room options. [Build and profiling instructions](README.md)
2. Install the signed build on the comparison phone. Keep the app in the foreground. Run `-sample <sample-id> -runs 4` in a fresh app process for each clip. Keep first and repeat results separate and record Low Power Mode and thermal state. Use the same clip order when comparing versions.
3. Export the per-run JSON timing receipts from the app’s `Documents/OpenSide` directory. From the app repository root, run the following command. It groups complete foreground runs by build, package, phone model, OS, clip and detector reuse. It reports excluded receipts and writes JSON to stdout.

   ```sh
   python3 Benchmarks/OpenSide/summarize_performance.py "$RECEIPT_DIR" > performance-summary.json
   ```

4. Append one step to the HTML report from the app repository root. Supply the receipts for that experiment and describe its output validation, including any differences or an unverified result.

   ```sh
   python3 Benchmarks/OpenSide/append_performance_step.py "$RECEIPT_DIR" \
     --title "$STEP_TITLE" --change "$CHANGE_TESTED" --revision "$TESTED_COMMIT" \
     --date "$MEASUREMENT_DATE" --parity "$OUTPUT_VALIDATION" --conditions "$RUN_CONDITIONS"
   ```

   Use an ISO date such as `2026-11-30`. The default protocol includes a first run and at least three repeats for each of the original clips. For a shorter series or measured subset, add `--partial`. The HTML labels the partial entry and shows deltas for comparable clips with at least three repeats per step. Commit the updated `Benchmarks/OpenSide/PERFORMANCE.html` alongside the experiment. Private receipts stay on the measurement machine.
