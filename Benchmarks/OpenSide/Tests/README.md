# Swing Match comparison test

Use an isolated, booted iPhone simulator with the generated Open Side benchmark already installed. The test sets a local username and fixture execution updates the simulator’s saved swing. It uses Xcode, Python 3 and [XcodeGen](https://github.com/yonaskolb/XcodeGen). Run from the repository root.

```sh
xcrun simctl list devices booted
sh Benchmarks/OpenSide/Tests/run-simulator.sh "$SIMULATOR_UDID"
```

Set `SIMULATOR_UDID` to the identifier listed for that simulator. For a custom benchmark bundle ID, pass it as a second argument. The runner reads the installed app's build configuration, uses the first bundled 2D reconstruction fixture when present, and otherwise opens the last saved reconstruction. XCTest reports a skip when the rig, match gallery or input is unavailable. A missing app, invalid build configuration or runtime failure fails the run.

The test checks identity after relaunch, tap-to-show controls, paused seeking, orbit, zoom, camera reset, resumed playback after a slider adjustment and a finger drag, and returning to replay. The test log and screenshots are in `build-openside-ui-tests/DerivedData/Logs/Test`. The harness does not ship in the iPhone app.
