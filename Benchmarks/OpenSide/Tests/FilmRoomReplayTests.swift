import XCTest

final class FilmRoomReplayTests: XCTestCase {
    func testFreshSwingPlaysVideoThenSoloThenComparison() throws {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: try XCTUnwrap(ProcessInfo.processInfo.environment["MATCH_TEST_APP_ID"]))
        app.launchArguments = ["-swingMatchEnabled", "YES", "-swingMatchUsername", ""]
        app.launch()
        let filmRoom = app.buttons["filmRoomModeButton"]
        try XCTSkipUnless(filmRoom.waitForExistence(timeout: 10), "No Film Room in this build.")
        filmRoom.tap()
        let library = app.buttons["Choose a clip"]
        try XCTSkipUnless(library.exists, "No bundled Film Room clips.")
        library.tap()
        let bruin = app.buttons.containing(NSPredicate(format: "label BEGINSWITH %@", "Bruin")).firstMatch
        try XCTSkipUnless(bruin.waitForExistence(timeout: 5), "Bruin clip is unavailable.")
        bruin.tap()
        app.buttons["runSampleSwing"].tap()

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
        XCTAssertEqual(user.label, "You")
        XCTAssertEqual(match.label, "Mark Vientos")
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
        XCTAssertTrue(app.buttons["Play Swing Match"].waitForExistence(timeout: 8))
        XCTAssertFalse(toggle.exists)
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
