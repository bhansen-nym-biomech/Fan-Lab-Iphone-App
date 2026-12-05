# MetsMocap team and invited TestFlight testers

MetsMocap is a landscape iPhone beta for recording a hitter, rebuilding the swing in 3D and comparing it with a Mets hitter average. Capture, inference and matching run on the phone. The beta has its own app identity and local swing history.

| App | Bundle ID |
| --- | --- |
| MetsMocap beta | `com.nymets.metsmocap` |
| Open Side development install | `com.nymets.fanlab.openside.dev` |
| Fan Lab development install | `com.nymets.fanlab.dev` |

## Prepare the archive

The selected build refreshes the hitter box every third frame, adds 5% padding on each side when it reuses the box and runs mixed-precision RTMPose-L on each available crop. The serial bat detector measures the tip and knob on every frame. The archive command below selects CPU-only Redshift.

Stage the verified `R2Bat.mlpackage` and its sibling `endpoint-model.json` in `private-data/Models/BatEndpoints/`, or set `METSMOCAP_BAT_ENDPOINT_PACKAGE` to the verified package path. Put `RTMPoseMixed.mlpackage` in `../body/` relative to the extracted AppleHitting handoff, or set `METSMOCAP_MIXED_BODY_PACKAGE`. The generator verifies the packages and writes the selected model identities and settings to `benchmark-config.json`.

Apple accepted the initial 1.0 build with the iOS 26.5 SDK and issued advisory
`ITMS-90725`. For uploads starting in April 2027, build with Xcode 27 and the
iOS 27 SDK or newer. The app’s minimum supported iOS version is a separate
deployment setting.

Use the private AppleHitting handoff, replay rigs, matching library and Film Room catalog for the tester group. From the Fan Lab repository root, set `APPLE_HITTING`, `REPLAY_RIGS`, `MATCH_LIBRARY` and `FILM_ROOM` to their directories. The Film Room directory contains `Samples.json` and the 12 MP4s it lists. Set `APPLE_TEAM_ID` to the program team’s identifier and `BUILD_NUMBER` to an unused positive build number for version 1.0. Set `APP_ICON` and `REPLAY_STUDIO` to the release artwork PNGs.

```sh
python3 Benchmarks/OpenSide/generate_project.py \
  --testflight --build-number "$BUILD_NUMBER" \
  --package-root "$APPLE_HITTING" --rigs "$REPLAY_RIGS" \
  --match-library "$MATCH_LIBRARY" --redshift-cpu-only \
  --samples "$FILM_ROOM" --app-icon "$APP_ICON" --studio-image "$REPLAY_STUDIO"

xcodebuild -project build-openside-testflight/FanLabOpenSideBenchmark.xcodeproj \
  -scheme FanLabOpenSideBenchmark -configuration Release \
  -destination 'generic/platform=iOS' DEVELOPMENT_TEAM="$APPLE_TEAM_ID" \
  -archivePath "build-openside-testflight/MetsMocap-1.0-${BUILD_NUMBER}.xcarchive" archive

python3 Benchmarks/OpenSide/verify_beta_archive.py \
  "build-openside-testflight/MetsMocap-1.0-${BUILD_NUMBER}.xcarchive" --require-match --require-samples
```

The generator verifies the model and rig manifests and checks that the roster embeddings use the reconstruction checkpoint. Supply `--studio-image /path/to/approved.png` for a custom backdrop. Pass `--app-icon /path/to/approved.png` to use the project artwork. Xcode receives a 1024-pixel opaque composite with its shape and proportions preserved. Private artwork stays in the ignored build directory. Version 1.0 starts at build 11 by default. If the Apple team registers a different explicit identifier, pass the same `--bundle-id` to the generator and archive checker.

To enable staff backup, add `--capture-bucket "$CAPTURE_BUCKET"` to the generator using the private capture bucket. A build with device enrollment also takes `--capture-broker "$CAPTURE_BROKER"` for the deployed HTTPS origin. Supply tester access files separately through a private channel. Access files never belong in the app bundle.

For shared leaderboards, pass `--competition-origin "$COMPETITION_ORIGIN"` to the generator and `--require-competition "$COMPETITION_ORIGIN"` to the archive checker. Only the HTTPS service address ships in the app. Give participants the room code privately.

This build includes the hitter detector, RTMPose-L, bat detector and Redshift checkpoint 28,720. The full matching build includes the private roster averages, portraits, rig meshes and Mets graphics. The beta opens on Camera. Film Room reads the bundled catalog and runs the selected clip through the on-device reconstruction and Swing Match models. The archive checker verifies the catalog and every clip checksum and rejects unrelated footage and field validation files. Permission prompts cover camera capture and landscape orientation. Library saves camera recordings and processed swings on-device. In builds configured for staff backup, new camera recordings queue automatically and upload after the phone is paired. Files sharing is off in the beta.

The archive includes the handoff's Ultralytics AGPL-3.0 notice for the two R2 detectors, the MMPose Apache-2.0 text and the RTMPose checkpoint notice. The upstream weight archive supplied no separate weight license. Confirm with the Mets model and content owners which invited audience can receive these weights, player imagery, roster averages and meshes. [Model rights and licensing](https://www.ultralytics.com/license)

## Invite testers

1. Select the Mets organization in the Apple Developer account. Register the explicit identifier `com.nymets.metsmocap` if it is available. In App Store Connect, open **My Apps → + → New App**. Enter **MetsMocap**, iOS, English (U.S.), the registered bundle ID and a unique internal SKU. Choose **Limited Access** for the appropriate app team. An Account Holder, Admin or App Manager can create the app record. [Register an App ID](https://developer.apple.com/help/account/identifiers/register-an-app-id/) · [Create an app record](https://developer.apple.com/help/app-store-connect/create-an-app-record/add-a-new-app/)
2. In Xcode Organizer choose **Distribute App → TestFlight & App Store**, sign with the same organization, and upload the archive once. That processed build can serve internal testers first and external testers after beta approval. Selecting **TestFlight Internal Only** would restrict the build to App Store Connect users. Uploading a build makes it available for TestFlight setup. Public App Store release requires a separate submission. [Xcode distribution workflow](https://developer.apple.com/documentation/xcode/distributing-your-app-for-beta-testing-and-releases/)
3. In **MetsMocap → TestFlight**, create an internal group, add the processed build to it for the team smoke test and paste the instructions below. The group can include App Store Connect users who have access to the app. Apple expires a TestFlight build after 90 days. [Internal testers](https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers)
4. Under **Test Information**, enter the beta description, a monitored feedback address, and a reachable beta-review contact with email and phone. The app uses camera capture without an account. Include the capture instructions in review notes. Use the [MetsMocap privacy policy](https://storage.googleapis.com/mets-p-cc034-baseball-systems-7line-public/metsmocap/privacy.html) for the TestFlight and App Privacy URL fields. The editable page is `docs/app-store/privacy.html`. Build 12 links to it from **… → Privacy**. [Apple test information](https://developer.apple.com/help/app-store-connect/test-a-beta-version/provide-test-information/)
5. Once the model and content owners clear the invited audience, create an **External Testing** group, select that same build and submit it for TestFlight App Review. Keep public invitation links disabled. After approval, invite recipients by email. They install Apple's TestFlight app on their iPhones and accept the invitation. They do not need a paid developer membership or an App Store Connect user role. Membership and public App Store availability are separate. [External TestFlight testing](https://developer.apple.com/help/app-store-connect/test-a-beta-version/invite-external-testers)

### What to Test

On Capture, tap **Who’s up?** to add or switch players and set their batting side. In **Leaderboards**, pick a Met and open **Competition** to join a room. On two phones, play the same Met and batting-side board in **Practice** or **Live** and check that both nicknames and scores appear.

To try a sample, open **Film Room → Choose a clip**. Select **Bruin**, turn on **Swing Match** and tap **Run sample swing**. Watch the progress bars advance through the match reveal and previews. Check that the final comparison shows you on the left and the matched hitter on the right. Tap **3D overlay** on the divider, then **Side by side** in the lower left. Try **Back** to revisit a stage. After one full pass of the final side-by-side view, tap **Complete** to return to your results.

Use an iPhone running iOS 18 or later. Open MetsMocap in landscape with the top of the phone on your left. Have someone film from the hitter's open side with their feet and bat fully in view. Set the batting side and turn on **Swing Match**. Start the countdown and swing once on cue. After the final side-by-side comparison, tap **Complete**. Live Capture should reopen with **Start countdown** ready for the next take.

After a swing finishes, close and reopen the app and tap **Library**. Open the processed swing to see its tracked video and 3D replay. On a paired iPhone, check that the camera clip shows **Backed up** after Google confirms receipt. Initial device pairing is available in **Library → Cloud backup**.

Check the hitter and bat in 3D, the matched Met, the match percentage and the timing of the overlaid swings. Drag to rotate, pinch to zoom, and tap the overlay for playback controls. Turn Swing Match off for a second take to test the regular replay. When reporting a problem, include the iPhone model, iOS version, build number and which step failed. TestFlight feedback can include a screenshot if you choose to send one.
