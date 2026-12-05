import XCTest

final class FavoriteMetUITests: XCTestCase {
    func testTwoPeopleStudyChallengeCompareAndReopenPracticeBoard() throws {
        continueAfterFailure = false
        let bundleID = try XCTUnwrap(ProcessInfo.processInfo.environment["MATCH_TEST_APP_ID"])
        let app = XCUIApplication(bundleIdentifier: bundleID)
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        openLindorBoard(app)
        app.buttons["challengeSide-R"].tap()
        app.buttons["challengeStudy"].tap()
        let study = app.sliders["challengeStudyScrubber"]
        XCTAssertTrue(study.waitForExistence(timeout: 10))
        study.adjust(toNormalizedSliderPosition: 0.60)
        app.buttons["challengeStudyReset"].tap()
        capture("Study Lindor in 3D")
        app.buttons["challengeStudyBack"].tap()
        selectPractice(app)
        selectParticipant("Rookie", app)
        capture("Lindor practice board")
        app.buttons["challengeStart"].tap()
        let firstScore = try process("Jack", app)
        let playback = app.buttons["favoriteComparisonPlay"]
        XCTAssertEqual(playback.label, "Play comparison", "The challenge starts paused.")
        let scrubber = app.sliders["matchOverlayScrubber"]
        XCTAssertTrue(scrubber.waitForExistence(timeout: 15))
        scrubber.adjust(toNormalizedSliderPosition: 0.64)
        let pose = try XCTUnwrap(scrubber.value as? String)
        let stage = app.descendants(matching: .any)["matchCarouselStage"].firstMatch
        XCTAssertTrue(stage.label.contains("on the left"))
        capture("Rookie versus Lindor side by side")
        app.buttons["favoriteComparisonOverlay"].tap()
        XCTAssertTrue(stage.label.contains("overlaid"))
        XCTAssertEqual(scrubber.value as? String, pose)
        capture("Same poses overlaid")

        let closest = app.buttons["compareClosestFavoriteChallenge"]
        if closest.exists {
            closest.tap()
            XCTAssertTrue(scrubber.waitForExistence(timeout: 15))
            XCTAssertEqual(app.staticTexts["favoriteTargetPercent"].label, firstScore)
            closest.tap()
        }
        app.buttons["retryFavoriteChallenge"].tap()
        selectParticipant("Slugger", app)
        let secondScore = try process("Bruin", app)
        app.buttons["matchStoryBack"].tap()

        let boards = app.buttons["favoriteMetBoardsButton"]
        if !app.buttons["challengeStudy"].exists {
            XCTAssertTrue(boards.waitForExistence(timeout: 10))
            boards.tap()
        }
        selectPractice(app)
        XCTAssertTrue(standing("Rookie", app).waitForExistence(timeout: 10))
        XCTAssertTrue(standing("Slugger", app).exists)
        capture("Two people on the same practice board")

        app.terminate()
        app.launch()
        XCTAssertTrue(boards.waitForExistence(timeout: 12))
        boards.tap()
        XCTAssertEqual(app.staticTexts["challengeTargetName"].label, "Francisco Lindor")
        XCTAssertTrue(standing("Rookie", app).exists)
        XCTAssertTrue(standing("Slugger", app).exists)
        app.segmentedControls["challengeBoardType"].buttons["Live"].tap()
        XCTAssertFalse(standing("Rookie", app).exists)
        XCTAssertFalse(standing("Slugger", app).exists)
        selectPractice(app)
        app.buttons["swingLibraryButton"].tap()
        let saved = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'swingLibraryEntry-'")).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 10))
        saved.tap()
        let reopened = app.staticTexts["favoriteTargetPercent"]
        XCTAssertTrue(reopened.waitForExistence(timeout: 15))
        XCTAssertEqual(reopened.label, secondScore)
    }

    private func openLindorBoard(_ app: XCUIApplication) {
        let boards = app.buttons["favoriteMetBoardsButton"]
        XCTAssertTrue(boards.waitForExistence(timeout: 12))
        boards.tap()
        let name = app.staticTexts["challengeTargetName"]
        XCTAssertTrue(name.waitForExistence(timeout: 10))
        if name.label != "Francisco Lindor" {
            let lindor = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'challengePlayer-' AND label == %@",
                                                          "Francisco Lindor")).firstMatch
            XCTAssertTrue(lindor.exists)
            lindor.tap()
        }
        XCTAssertEqual(name.label, "Francisco Lindor")
    }

    private func selectPractice(_ app: XCUIApplication) {
        let practice = app.segmentedControls["challengeBoardType"].buttons["Practice"]
        XCTAssertTrue(practice.waitForExistence(timeout: 8))
        if !practice.isSelected { practice.tap() }
    }

    private func selectParticipant(_ nickname: String, _ app: XCUIApplication) {
        let picker = app.buttons["challengeParticipantPicker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        picker.tap()
        let existing = app.buttons[nickname]
        if existing.exists {
            existing.tap()
        } else {
            // UIKit may expose a SwiftUI menu item by its title.
            let add = app.buttons["challengeNewParticipant"]
            (add.exists ? add : app.buttons["Add player"]).tap()
            let field = app.alerts.textFields.firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 5))
            field.tap()
            field.typeText(nickname)
            app.alerts.buttons["Use nickname"].tap()
        }
        XCTAssertTrue(picker.label.contains(nickname))
    }

    private func process(_ clip: String, _ app: XCUIApplication) throws -> String {
        let choose = app.buttons["Choose a clip"]
        try XCTSkipUnless(choose.waitForExistence(timeout: 10), "This build has no playable Film Room sample pack.")
        choose.tap()
        let sample = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", clip)).firstMatch
        try XCTSkipUnless(sample.waitForExistence(timeout: 5), "\(clip) is unavailable in this sample pack.")
        sample.tap()
        app.buttons["runSampleSwing"].tap()
        let result = app.staticTexts["favoriteTargetPercent"]
        XCTAssertTrue(result.waitForExistence(timeout: 360), "Expected a scored target from this processed clip.")
        XCTAssertTrue(result.label.contains("%"))
        return result.label
    }

    private func standing(_ nickname: String, _ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH 'challengeStanding-' AND label CONTAINS %@", nickname)).firstMatch
    }

    private func capture(_ name: String) {
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}
