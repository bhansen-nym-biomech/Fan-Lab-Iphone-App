# Fan Lab — iPhone app

The native **Fan Lab batting app**, including all Swift source, the Xcode project, app icon, model packages, model schemas/scalers, 3D display geometry, and synthetic test fixtures needed to build it on a new Mac and run it on an iPhone.

This imports the existing **version 0.5 / build 7** app. It records a short swing, analyzes body and bat observations on-device, and presents synchronized video and estimated 3D replay. The companion [video-to-2d-skele repository](https://github.com/jramsdell-nym/video-to-2d-skele) holds YOLO development, training, and standalone 2D video inference.

## Get the complete project

For the landscape **MetsMocap** camera, Mets Man replay and swing-matching beta,
use the [Open Side setup](Benchmarks/OpenSide/README.md) and the
[TestFlight release guide](Benchmarks/OpenSide/TESTFLIGHT.md). This target uses
the private model and motion-library handoff. The `FanLab` scheme below builds
the original app.

Use a Mac with Xcode and an iPhone on **iOS 18 or later**. The import is checked with Xcode 26.6 / iOS 26.5 SDK. Install [Git LFS](https://git-lfs.com/) before cloning: the model and geometry files are stored in LFS.

```sh
git lfs install
git clone https://github.com/jramsdell-nym/Fan-Lab-Iphone-App.git
cd Fan-Lab-Iphone-App
git lfs pull
python3 scripts/verify_assets.py
open FanLab.xcodeproj
```

No CocoaPods, npm, cloud account, model download service, or model conversion is needed to build the app. The already-converted Core ML packages are included. Python 3 is only used for the optional verification and project-generation utilities.

## Build and launch on a new iPhone

1. In **Xcode → Settings → Apple Accounts**, sign in with the Apple Account you will use for development.
2. Open `FanLab.xcodeproj`, select the **FanLab** target, then **Signing & Capabilities**. Leave **Automatically manage signing** enabled, select your team, and replace `com.example.fanlab` with a unique bundle identifier for your team. Select the same team for the test targets if you plan to run device tests.
3. Connect and unlock your iPhone, trust the Mac when prompted, and enable **Settings → Privacy & Security → Developer Mode** on the phone. Complete its restart/confirmation flow if requested.
4. Select the **FanLab** scheme and your iPhone as the run destination. Press **Run (⌘R)**. Xcode builds, signs, installs, and launches the app. Accept camera/motion access prompts, choose the batting side, and use a well-lit scene with one batter visible.

Apple documents [running on a device](https://developer.apple.com/documentation/xcode/building-and-running-an-app) and [enabling Developer Mode](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device). Signing credentials and provisioning profiles are local to each developer; they are not repository assets. An unsigned build cannot be installed directly on an iPhone.

For an existing installed copy, use its existing team and bundle identifier if you intend to update it in place. The generic default creates a separate app identity and does not migrate saved recordings automatically.

## Simulator

Choose an installed iPhone simulator and press Run. The simulator cannot validate the physical camera, exposure, or motion sensors. For a synthetic demo, add `--ui-testing` to **Product → Scheme → Edit Scheme → Run → Arguments**. This enables the app's generated fixture flow; do not treat the synthetic result as a real swing or accuracy test.

Command-line compile checks:

```sh
xcodebuild -project FanLab.xcodeproj -scheme FanLab \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath build-simulator CODE_SIGNING_ALLOWED=NO build

xcodebuild -project FanLab.xcodeproj -scheme FanLab \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build-device CODE_SIGNING_ALLOWED=NO build
```

The second command checks device compilation only. For signing and installation, use the Xcode flow above or provide your own signing configuration.

The [open-side iPhone benchmark](Benchmarks/OpenSide/README.md) measures time to the first 3D replay frame using a team-supplied Core ML package. It builds as a separate Xcode project.

## Tests

```sh
xcrun simctl list devices available
# Replace SIMULATOR_ID with an installed iPhone simulator identifier.
xcodebuild -project FanLab.xcodeproj -scheme FanLab \
  -destination 'platform=iOS Simulator,id=SIMULATOR_ID' \
  -derivedDataPath build-tests -only-testing:FanLabTests \
  CODE_SIGNING_ALLOWED=NO test
```

The unit suite covers timing, orientation, letterboxing, bat decoding, geometry, and model contracts/parity. Six tests requiring private real-video or pose fixtures skip when those fixtures are absent; a physical-camera test also skips on the simulator. The source for those tests is retained. All synthetic model-contract fixtures are bundled. Device camera tests and the recorded-video UI test require separate local setup and are not part of the command above.

See [validation notes](docs/validation.md) for the actual results from this import.

## Included runtime assets

| Folder | Purpose |
| --- | --- |
| `FanLab/` | Capture, 2D detection, motion reconstruction, replay, and app UI |
| `Vendor/bat-tracking-v1/` | Existing FP32 YOLO bat detector (`BatEndpoint.mlpackage`) |
| `Vendor/hitting-body-bat-ios-v2/` | Joint body/bat model (`HittingBatMotion.mlpackage`), schema, scaler, reference code, and weights |
| `Vendor/hitting-motion-ios-v1/` | Earlier body-only model and compatibility/reference assets |
| `Vendor/kinatrax-display-v1/` | Converted display geometry and geometry metadata |
| `FanLabTests/`, `FanLabUITests/` | Unit/integration and UI test source |
| `scripts/` | Asset verification, project generation, reference checks, and conversion helpers |

The app's body detector remains **Apple Vision**, and its bat detector remains the existing November 9 checkpoint. The newer November 18 body/bat YOLO models in the companion repository are **not automatically substituted** into this app. Model upgrades should be reviewed and validated explicitly.

## Regenerate the project

The committed Xcode project is ready to open. After changing its source/resource inventory, regenerate it with:

```sh
python3 scripts/generate_project.py
```

The generator defaults to no signing team and `com.example.fanlab`. To generate a local signing configuration:

```sh
FANLAB_DEVELOPMENT_TEAM=YOUR_TEAM_ID \
FANLAB_BUNDLE_IDENTIFIER=com.yourcompany.fanlab \
python3 scripts/generate_project.py
```

Regeneration resets manual project settings to the supplied/default configuration. Do not commit personal signing configuration. Optional private fixtures are added to the test target only if they exist locally.

## Scope and data

Saved recordings stay in the app's local Documents directory. Private training data, phone recordings, credentials, provisioning profiles, and historical build outputs are not included. Model packages and synthetic fixtures retain their original hashes; `scripts/verify_assets.py` verifies the packaged assets against `ASSET_SHA256SUMS.txt`.

The 3D output is an estimate in normalized body units. It does not establish measured physical bat speed, validated biomechanics, or accuracy on a new camera/view. A denser model query grid does not increase the camera's measured temporal resolution. Display alignment is separate from saved predictions.

The existing Ultralytics license notice is preserved at `Vendor/bat-tracking-v1/BAT-LICENSE.txt`. Other vendor assets retain their provenance. This import does not assign a new permissive license or grant additional rights to third-party assets or omitted training data.
