import XCTest

final class CameraLibraryReplayTests: XCTestCase {
    func testRecordingCueFollowsCountdownAndClears() throws {
        continueAfterFailure = false
        try XCTSkipUnless(ProcessInfo.processInfo.environment["COMPETITION_TEST_WRITES"] == "YES",
                          "This camera fixture also exercises the private cloud backup.")
        let app = XCUIApplication(bundleIdentifier: try XCTUnwrap(ProcessInfo.processInfo.environment["MATCH_TEST_APP_ID"]))
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launchArguments = ["-simulate-camera", "jack", "-frames", "120"]
        app.launch()
        let start = app.buttons["startCameraCountdown"]
        let cancel = app.buttons["cancelCameraCountdown"]
        let number = app.descendants(matching: .any)["swingCountdownNumber"].firstMatch
        let swing = app.descendants(matching: .any)["swingRecordingCue"].firstMatch
        XCTAssertTrue(start.waitForExistence(timeout: 10))
        start.tap()
        XCTAssertTrue(number.waitForExistence(timeout: 5))
        XCTAssertFalse(swing.exists)
        cancel.tap()
        XCTAssertTrue(start.waitForExistence(timeout: 3))
        XCTAssertFalse(swing.waitForExistence(timeout: 4), "A canceled countdown must never give the swing cue.")

        start.tap()
        XCTAssertTrue(number.waitForExistence(timeout: 5))
        XCTAssertFalse(swing.exists)
        XCTAssertTrue(swing.waitForExistence(timeout: 5))
        let cueFrame = swing.frame
        XCTAssertEqual(cueFrame.midX, app.frame.midX, accuracy: 2)
        XCTAssertEqual(cueFrame.midY, app.frame.midY, accuracy: 2)
        capture("SWING recording cue")
        XCTAssertEqual(swing.label.uppercased(), "SWING!")
        XCTAssertFalse(number.exists)
        XCTAssertTrue(app.images["processingSwingStill"].waitForExistence(timeout: 12))
        XCTAssertFalse(swing.exists, "The recording cue must clear at the end of the take.")
    }

    func testLibraryShowsAutomaticSyncWithoutAKey() throws {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: try XCTUnwrap(ProcessInfo.processInfo.environment["MATCH_TEST_APP_ID"]))
        app.launch()
        let library = app.buttons["swingLibraryButton"]
        XCTAssertTrue(library.waitForExistence(timeout: 10))
        library.tap()
        let settings = app.buttons["swingLibraryConfigureBackup"]
        try XCTSkipUnless(settings.waitForExistence(timeout: 5), "This build was generated without a backup bucket.")
        settings.tap()
        XCTAssertTrue(app.staticTexts["cameraBackupSummary"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["importCaptureGrant"].exists)
        XCTAssertFalse(app.switches["automaticCaptureBackup"].exists)
        capture("Automatic capture sync")

    }

    func testMigratedSwingOpensIn3D() throws {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: try XCTUnwrap(ProcessInfo.processInfo.environment["MATCH_TEST_APP_ID"]))
        app.launch()
        let library = app.buttons["swingLibraryButton"]
        XCTAssertTrue(library.waitForExistence(timeout: 10))
        library.tap()
        let migrated = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "3D replay only")).firstMatch
        try XCTSkipUnless(migrated.waitForExistence(timeout: 5), "No reconstruction saved by a pre-library build.")
        migrated.tap()
        XCTAssertTrue(app.staticTexts["intro3DStage"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.descendants(matching: .any)["introVideoPiP"].exists)
        XCTAssertFalse(app.staticTexts["introVideoStage"].exists)
        app.buttons["introClose"].tap()
        XCTAssertTrue(library.waitForExistence(timeout: 8))
    }

    func testCompleteFromLiveCameraReadiesNextCapture() throws {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: try XCTUnwrap(ProcessInfo.processInfo.environment["MATCH_TEST_APP_ID"]))
        app.launchArguments = ["-swingMatchEnabled", "YES", "-frames", "60"]
        app.launch()
        let live = app.descendants(matching: .any)["cameraOperatorStatus"].firstMatch
        try XCTSkipUnless(live.waitForExistence(timeout: 10), "Requires an authorized live preview and a swing input.")
        let start = app.buttons["startCameraCountdown"]
        XCTAssertTrue(start.isEnabled && start.isHittable)
        start.tap()
        let spin = app.buttons["skipMatchSpin"]
        XCTAssertTrue(spin.waitForExistence(timeout: 360), "The camera take should reach Swing Match.")
        spin.tap()
        let reveal = app.buttons["skipMatchReveal"]
        XCTAssertTrue(reveal.waitForExistence(timeout: 8))
        reveal.tap()
        let complete = app.buttons["completeSwingMatch"]
        XCTAssertTrue(complete.waitForExistence(timeout: 45))
        complete.tap()
        XCTAssertTrue(live.waitForExistence(timeout: 10), "Complete should restart the live camera preview.")
        XCTAssertTrue(app.buttons["cameraModeButton"].isSelected)
        XCTAssertTrue(start.isEnabled && start.isHittable)
        XCTAssertFalse(app.buttons["watchSwingReplay"].exists)
        XCTAssertFalse(app.buttons["cancelCameraCountdown"].exists)
        capture("Live camera ready for another swing after Complete")
        start.tap()
        let cancel = app.buttons["cancelCameraCountdown"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 8))
        cancel.tap()
        XCTAssertTrue(start.waitForExistence(timeout: 8))
    }

    func testFreshSwingPlaysVideoThenSoloThenComparison() throws {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: try XCTUnwrap(ProcessInfo.processInfo.environment["MATCH_TEST_APP_ID"]))
        try XCTSkipUnless(ProcessInfo.processInfo.environment["COMPETITION_TEST_WRITES"] == "YES",
                          "This camera fixture also exercises the private cloud backup.")
        app.launchArguments = ["-simulate-camera", "bruin", "-swingMatchEnabled", "YES", "-frames", "120"]
        app.launch()
        let start = app.buttons["startCameraCountdown"]
        XCTAssertTrue(start.waitForExistence(timeout: 10))
        start.tap()
        let still = app.images["processingSwingStill"]
        XCTAssertTrue(still.waitForExistence(timeout: 30))
        XCTAssertTrue(app.staticTexts["swingProcessingFrames"].waitForExistence(timeout: 10))
        let video = app.staticTexts["introVideoStage"]
        XCTAssertTrue(video.waitForExistence(timeout: 360), "Expected the tracked video first.")
        capture("Fullscreen video and 2D overlay")
        let solo = app.staticTexts["intro3DStage"]
        XCTAssertTrue(solo.waitForExistence(timeout: 20))
        XCTAssertTrue(app.descendants(matching: .any)["introVideoPiP"].waitForExistence(timeout: 4))
        capture("Solo 3D and synchronized video")
        XCTAssertTrue(app.buttons["skipMatchSpin"].waitForExistence(timeout: 35))
        let toggle = app.buttons["toggle3DOverlay"]
        let complete = app.buttons["completeSwingMatch"]
        XCTAssertFalse(complete.exists)
        XCTAssertTrue(toggle.waitForExistence(timeout: 45))
        let stage = app.descendants(matching: .any)["matchCarouselStage"]
        stage.coordinate(withNormalizedOffset: CGVector(dx: 0.31, dy: 0.44)).tap()
        let playback = app.buttons["pauseMatchOverlay"]
        playback.tap()
        XCTAssertEqual(playback.label, "Play swing comparison")
        let scrubber = app.sliders["matchOverlayScrubber"]
        scrubber.adjust(toNormalizedSliderPosition: 1)
        XCTAssertFalse(complete.exists, "Seeking to the last pose must not count as playing a full split pass.")
        scrubber.adjust(toNormalizedSliderPosition: 0)
        playback.tap()
        stage.coordinate(withNormalizedOffset: CGVector(dx: 0.31, dy: 0.44)).tap()
        let user = app.staticTexts["matchOverlayUsername"]
        let match = app.staticTexts["matchOverlayPlayerName"]
        XCTAssertLessThan(user.frame.midX, match.frame.midX)
        XCTAssertFalse(user.label.isEmpty)
        let matchedPlayer = match.label
        XCTAssertFalse(matchedPlayer.isEmpty)
        XCTAssertEqual(toggle.label, "3D overlay")
        XCTAssertTrue(app.descendants(matching: .any)["matchHeaderLogo"].exists)
        XCTAssertTrue(complete.waitForExistence(timeout: 18))
        capture("Final side-by-side comparison")
        toggle.tap()
        XCTAssertTrue(waitForLabel("Side by side", on: toggle))
        capture("Toggled 3D overlay")
        toggle.tap()
        XCTAssertTrue(waitForLabel("3D overlay", on: toggle))
        complete.tap()
        XCTAssertTrue(start.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["cameraModeButton"].isSelected)
        XCTAssertFalse(toggle.exists)

        let swingLibrary = app.buttons["swingLibraryButton"]
        XCTAssertTrue(swingLibrary.waitForExistence(timeout: 6))
        swingLibrary.tap()
        let allSwings = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "swingLibraryEntry-"))
        let saved = allSwings.firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 8), "The processed swing should be first in the library.")
        XCTAssertTrue(saved.label.contains("Camera swing"))
        let savedID = saved.identifier
        let savedCount = allSwings.count
        capture("Captured swing in the library")

        app.terminate()
        app.launch()
        XCTAssertTrue(swingLibrary.waitForExistence(timeout: 8))
        swingLibrary.tap()
        let restored = app.buttons[savedID]
        XCTAssertTrue(restored.waitForExistence(timeout: 8))
        restored.tap()
        XCTAssertTrue(video.waitForExistence(timeout: 8), "Opening the library should replay the tracked video directly.")
        XCTAssertTrue(solo.waitForExistence(timeout: 20))
        XCTAssertTrue(app.descendants(matching: .any)["introVideoPiP"].waitForExistence(timeout: 4))
        app.buttons["introNext"].tap()
        XCTAssertTrue(app.buttons["skipMatchSpin"].waitForExistence(timeout: 18))
        app.buttons["skipMatchSpin"].tap()
        let reveal = app.buttons["skipMatchReveal"]
        XCTAssertTrue(reveal.waitForExistence(timeout: 8))
        reveal.tap()
        XCTAssertTrue(match.waitForExistence(timeout: 8))
        XCTAssertEqual(match.label, matchedPlayer)
        XCTAssertTrue(complete.waitForExistence(timeout: 30))
        complete.tap()
        XCTAssertTrue(swingLibrary.waitForExistence(timeout: 8))
        XCTAssertTrue(swingLibrary.isSelected)
        XCTAssertTrue(restored.waitForExistence(timeout: 8))
        XCTAssertEqual(allSwings.count, savedCount, "Replaying a saved swing must not create a second processed entry.")
        app.buttons["cameraModeButton"].tap()
        XCTAssertTrue(app.buttons["startCameraCountdown"].waitForExistence(timeout: 8))
    }

    private func waitForLabel(_ label: String, on element: XCUIElement) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", label), object: element)
        return XCTWaiter.wait(for: [expectation], timeout: 20) == .completed
    }

    private func capture(_ name: String) {
        let evidence = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        evidence.name = name
        evidence.lifetime = .keepAlways
        add(evidence)
    }
}
