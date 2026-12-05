# Swing Match and Swing Library tests

Use an isolated, booted iPhone simulator with the generated Open Side benchmark already installed. The test sets a local username and fixture execution updates the simulator’s saved swing. It uses Xcode, Python 3 and [XcodeGen](https://github.com/yonaskolb/XcodeGen). Run from the repository root.

```sh
xcrun simctl list devices booted
sh Benchmarks/OpenSide/Tests/run-simulator.sh "$SIMULATOR_UDID"
```

Set `SIMULATOR_UDID` to the identifier listed for that simulator. For a custom benchmark bundle ID, pass it as a second argument. The runner reads the installed app's build configuration, uses the first bundled 2D reconstruction fixture when present, and otherwise opens the last saved reconstruction. XCTest reports a skip when the rig, match gallery or input is unavailable. A missing app, invalid build configuration or runtime failure fails the run.

The test checks identity after relaunch, tap-to-show controls, paused seeking, orbit, zoom, camera reset, resumed playback after a slider adjustment and a finger drag, and returning to replay. The test log and screenshots are in `build-openside-ui-tests/DerivedData/Logs/Test`. The harness does not ship in the iPhone app.

The favorite-player test uses two Film Room clips and two local nicknames. It studies Lindor’s right-handed swing, checks the target and closest-player comparison, switches from side by side to overlay at the same frame, and reopens the saved challenge. It verifies that both scores survive relaunch on the Practice board and stay off the Live board. Store tests cover lower-scoring retries, exact ties, and separate reference and model versions.

With the Film Room catalog installed, the suite processes Bruin, relaunches the app and opens the same saved take from Swing Library. It checks the tracked video, synchronized picture-in-picture, match and library entry count. Installing over a pre-library build with a saved swing also exercises migration to 3D replay. The cloud settings test requires a configured capture bucket and a simulator without an imported upload access file. It checks the off-by-default state without transmitting a clip.

The live camera writer test can also run on a Mac with Xcode. It encodes synthetic frames into a movie and reads them back to check the image sequence and timestamps. Run from the repository root.

```sh
xcrun swiftc -D LIVE_WRITER_STANDALONE -parse-as-library \
  Benchmarks/OpenSide/LiveSwingMovieWriter.swift \
  Benchmarks/OpenSide/Tests/LiveSwingMovieWriterTests.swift -o /tmp/mets-live-writer-test
/tmp/mets-live-writer-test
```
