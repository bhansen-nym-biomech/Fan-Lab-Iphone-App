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

Set `APPLE_HITTING`, `REPLAY_RIGS` and `MATCH_LIBRARY` to the release asset directories and `REPLAY_STUDIO` to the backdrop PNG. Set `APPLE_TEAM_ID` to the Sterling Mets LP team ID and `BUILD_NUMBER` to the next unused build number for version 1.0. The generator uses the tracked, full-bleed **City Lightbox** icon in `Assets/Beta.xcassets/AppIcon.appiconset/MetsMocap.png` by default.

Set `CAPTURE_BUCKET` to `mets-d-cc036-metsmocap-captures`. Set `CAPTURE_ORIGIN` and `COMPETITION_ORIGIN` to HTTPS origins serving the v2 capture and global leaderboard APIs. The current preview origins are `https://metsmocap-sync-preview-164611673133.us-east4.run.app` and `https://metsmocap-global-preview-164611673133.us-east4.run.app`, respectively. They require Cloud Run IAM credentials. Before distributing a build, provide an HTTPS gateway reachable from the phone that forwards App Attest requests to the private services. If the gateway origins change, regenerate the project with the new URLs. [Capture service](CaptureStorage/Sync/README.md) · [Global standings](CompetitionStorage/README.md)

Enable App Attest for the explicit MetsMocap App ID and use a signing profile that includes the production App Attest entitlement.

```sh
python3 Benchmarks/OpenSide/generate_project.py \
  --testflight --build-number "$BUILD_NUMBER" \
  --package-root "$APPLE_HITTING" --rigs "$REPLAY_RIGS" \
  --match-library "$MATCH_LIBRARY" --redshift-cpu-only --studio-image "$REPLAY_STUDIO" \
  --capture-bucket "$CAPTURE_BUCKET" --capture-broker "$CAPTURE_ORIGIN" \
  --competition-origin "$COMPETITION_ORIGIN" --app-attest-environment production

xcodebuild -project build-openside-testflight/FanLabOpenSideBenchmark.xcodeproj \
  -scheme FanLabOpenSideBenchmark -configuration Release \
  -destination 'generic/platform=iOS' DEVELOPMENT_TEAM="$APPLE_TEAM_ID" \
  -archivePath "build-openside-testflight/MetsMocap-1.0-${BUILD_NUMBER}.xcarchive" archive

python3 Benchmarks/OpenSide/verify_beta_archive.py \
  "build-openside-testflight/MetsMocap-1.0-${BUILD_NUMBER}.xcarchive" \
  --require-match --require-capture-backup --require-competition "$COMPETITION_ORIGIN"
```

The generator verifies the model and rig manifests and checks that the roster embeddings use the reconstruction checkpoint. The beta packages the hitter detector, RTMPose-L, bat detector, Redshift checkpoint 28,720, roster averages, portraits and replay rigs. It opens on Capture and has Library and Leaderboards tabs. Capture footage queues for private backup even if processing fails. Successful solves also queue their tracking, 3D motion, embedding and match results.

The archive includes the handoff's Ultralytics AGPL-3.0 notice for the two R2 detectors, the MMPose Apache-2.0 text and the RTMPose checkpoint notice. The upstream weight archive supplied no separate weight license. Confirm with the Mets model and content owners which invited audience can receive these weights, player imagery, roster averages and meshes. [Model rights and licensing](https://www.ultralytics.com/license)

## Invite testers

1. Select the Mets organization in the Apple Developer account. Register the explicit identifier `com.nymets.metsmocap` if it is available. In App Store Connect, open **My Apps → + → New App**. Enter **MetsMocap**, iOS, English (U.S.), the registered bundle ID and a unique internal SKU. Choose **Limited Access** for the appropriate app team. An Account Holder, Admin or App Manager can create the app record. [Register an App ID](https://developer.apple.com/help/account/identifiers/register-an-app-id/) · [Create an app record](https://developer.apple.com/help/app-store-connect/create-an-app-record/add-a-new-app/)
2. In Xcode Organizer choose **Distribute App → TestFlight & App Store**, sign with the same organization, and upload the archive once. That processed build can serve internal testers first and external testers after beta approval. Selecting **TestFlight Internal Only** would restrict the build to App Store Connect users. Uploading a build makes it available for TestFlight setup. Public App Store release requires a separate submission. [Xcode distribution workflow](https://developer.apple.com/documentation/xcode/distributing-your-app-for-beta-testing-and-releases/)
3. In **MetsMocap → TestFlight**, create an internal group, add the processed build to it for the team smoke test and paste the instructions below. The group can include App Store Connect users who have access to the app. Apple expires a TestFlight build after 90 days. [Internal testers](https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers)
4. Under **Test Information**, enter the beta description, a monitored feedback address, and a reachable beta-review contact with email and phone. The app uses camera capture without an account. Include the capture instructions in review notes. Use the [MetsMocap privacy policy](https://storage.googleapis.com/mets-p-cc034-baseball-systems-7line-public/metsmocap/privacy.html) for the TestFlight and App Privacy URL fields. The editable page is `docs/app-store/privacy.html`. Build 12 links to it from **… → Privacy**. [Apple test information](https://developer.apple.com/help/app-store-connect/test-a-beta-version/provide-test-information/)
5. Once the model and content owners clear the invited audience, create an **External Testing** group, select that same build and submit it for TestFlight App Review. Keep public invitation links disabled. After approval, invite recipients by email. They install Apple's TestFlight app on their iPhones and accept the invitation. They do not need a paid developer membership or an App Store Connect user role. Membership and public App Store availability are separate. [External TestFlight testing](https://developer.apple.com/help/app-store-connect/test-a-beta-version/invite-external-testers)

### What to Test

Use a physical iPhone running iOS 18 or later. On Capture, tap **Who’s up?** to add or switch players and set their batting side. In **Leaderboards**, choose a Met, tap **Study 3D Swing** to explore the replay, then **Try to Match** to enter the global challenge. Switch hitters share a single player leaderboard across both batting sides.

Film from the hitter’s open side with feet and bat in view. Turn on **Swing Match**, start the countdown and swing once on **SWING!**. Check that the camera preview and saved recording stay upright in both landscape orientations. On a phone with a rear torch, check for two flashes at recording start and one at stop. Tap **Complete** after the final comparison to return to Capture.

Before inviting testers, verify App Attest enrollment and a real upload through the gateway on a physical phone. In **Library**, check the capture’s sync status, then confirm receipt of the source video and successful solve artifacts in the private bucket. Complete an eligible challenge and verify the score appears for that Met on a second device.

Check the hitter and bat in 3D, the matched Met, the match percentage and the timing of the overlaid swings. Drag to rotate, pinch to zoom, and tap the overlay for playback controls. Turn Swing Match off for a second take to test the regular replay. When reporting a problem, include the iPhone model, iOS version, build number and which step failed. TestFlight feedback can include a screenshot if you choose to send one.
