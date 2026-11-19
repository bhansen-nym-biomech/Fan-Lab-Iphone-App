# Repository import validation — November 19, 2026

Validated from this new checkout using Xcode 26.6 (17F113), the iOS 26.5 SDK, and an iPhone 17 Pro simulator running iOS 26.5.

- All 20 production Swift files match the existing version 0.5 / build 7 app byte-for-byte.
- All 88 bundled model, geometry, schema, icon, and synthetic-fixture assets pass `scripts/verify_assets.py`.
- A clean generic iOS Simulator build succeeded.
- A clean generic physical-iPhone build succeeded with `CODE_SIGNING_ALLOWED=NO`. This checks compilation; it is not a signed installation on a new phone.
- The unit/integration suite completed 69 tests: 62 passed, 7 skipped, 0 failures. Six skips require private real-image/video or pose fixtures omitted from the public repository. One requires a physical-camera scene. Synthetic model parity, geometry, orientation, and replay/timing checks ran.
- The `testCountdownCaptureReplayAndRetry` UI test passed on the simulator, exercising launch, synthetic capture, replay, view controls, retry, and batting-side settings.

The copied project replaces the previous personal signing configuration with an empty team and `com.example.fanlab`. Developers select their own team and unique bundle identifier before installing on a physical phone. No signing certificates, device identifiers, private recordings, or provisioning profiles are committed.

The original model weights and runtime behavior are unchanged. Packaging/build checks and synthetic parity do not establish real-phone model accuracy or a new device performance benchmark.
