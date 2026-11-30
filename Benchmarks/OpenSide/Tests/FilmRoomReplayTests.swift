import XCTest

final class FilmRoomReplayTests: XCTestCase {
    func testFreshSwingPlaysVideoThenSoloThenComparison() throws {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: try XCTUnwrap(ProcessInfo.processInfo.environment["MATCH_TEST_APP_ID"]))
        app.launchArguments = ["-swingMatchEnabled", "YES"]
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
        XCTAssertTrue(toggle.waitForExistence(timeout: 35))
        let user = app.staticTexts["matchOverlayUsername"]
        let match = app.staticTexts["matchOverlayPlayerName"]
        XCTAssertLessThan(user.frame.midX, match.frame.midX)
        XCTAssertEqual(match.label, "Mark Vientos")
        XCTAssertTrue(waitForLabel("Side by side", on: toggle))
        XCTAssertTrue(waitForLabel("3D overlay", on: toggle))
        capture("Final side-by-side comparison")
        toggle.tap()
        XCTAssertTrue(waitForLabel("Side by side", on: toggle))
        capture("Toggled 3D overlay")
        toggle.tap()
        XCTAssertTrue(waitForLabel("3D overlay", on: toggle))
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
