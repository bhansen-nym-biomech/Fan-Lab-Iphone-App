import XCTest

final class FavoriteMetUITests: XCTestCase {
    func testStudyAndChallengeFromGlobalBoard() throws {
        let app = try launchCamera("jack")
        openLindorBoard(app)
        XCTAssertFalse(app.buttons["filmRoomModeButton"].exists)
        XCTAssertFalse(app.segmentedControls["competitionBoardScope"].exists)
        XCTAssertFalse(app.segmentedControls["challengeBoardType"].exists)
        XCTAssertFalse(app.buttons["competitionJoin"].exists)
        let study = app.buttons["challengeStudy"]
        let start = app.buttons["challengeStart"]
        XCTAssertEqual(study.label, "Study 3D Swing")
        XCTAssertEqual(start.label, "Try to Match")
        XCTAssertTrue(study.isHittable && start.isHittable)
        rotate(.landscapeRight, app: app, control: start)
        XCTAssertTrue(study.isHittable && start.isHittable)
        capture("Player bio in opposite landscape")
        app.buttons["challengeSide-R"].tap()
        capture("Player bio and global standings")
        study.tap()
        let scrubber = app.sliders["challengeStudyScrubber"]
        XCTAssertTrue(scrubber.waitForExistence(timeout: 10))
        scrubber.adjust(toNormalizedSliderPosition: 0.60)
        app.buttons["challengeStudyReset"].tap()
        capture("Study 3D Swing")
        app.buttons["studyChallengeStart"].tap()
        selectParticipant("Switch Demo", app, hand: "S")
        XCTAssertTrue(app.buttons["startCameraCountdown"].waitForExistence(timeout: 10))
        capture("Capture with the phone tilted right")
        rotate(.landscapeLeft, app: app, control: app.buttons["startCameraCountdown"])
        XCTAssertTrue(app.buttons["startCameraCountdown"].isHittable)
        capture("Capture with the phone tilted left")
        let quickR = app.buttons["captureQuickRHH"]
        if quickR.exists { quickR.tap() }
        openLindorBoard(app)
        app.buttons["challengeStart"].tap()
        XCTAssertTrue(app.buttons["cameraModeButton"].isSelected)
    }

    // Run in order on two separate simulator installations with private cloud QA enabled.
    func testGlobalDeviceOneScoresRightHandedReference() throws {
        let app = try cloudCamera("jack")
        openLindorBoard(app)
        try playCameraChallenge(in: app, nickname: "QA Cedar", hand: "R", reference: "R")
    }

    func testGlobalDeviceTwoScoresLeftHandedReference() throws {
        let app = try cloudCamera("bruin")
        openLindorBoard(app)
        app.buttons["challengeSide-L"].tap()
        XCTAssertTrue(sharedStanding("QA Cedar", app).waitForExistence(timeout: 30))
        try playCameraChallenge(in: app, nickname: "QA Maple", hand: "L", reference: "L")
        XCTAssertTrue(sharedStanding("QA Cedar", app).exists)
        app.buttons["challengeSide-R"].tap()
        XCTAssertTrue(sharedStanding("QA Maple", app).waitForExistence(timeout: 15))
        capture("One global board for both Lindor swings")
    }

    func testGlobalDeviceOneSeesSecondPlayer() throws {
        let app = try cloudCamera("jack")
        openLindorBoard(app)
        XCTAssertTrue(sharedStanding("QA Maple", app).waitForExistence(timeout: 30))
        XCTAssertTrue(sharedStanding("QA Cedar", app).exists)
    }

    private func launchCamera(_ fixture: String) throws -> XCUIApplication {
        continueAfterFailure = false
        let id = try XCTUnwrap(ProcessInfo.processInfo.environment["MATCH_TEST_APP_ID"])
        let app = XCUIApplication(bundleIdentifier: id)
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launchArguments = ["-simulate-camera", fixture, "-swingMatchEnabled", "YES"]
        app.launch()
        return app
    }

    private func cloudCamera(_ fixture: String) throws -> XCUIApplication {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["COMPETITION_TEST_WRITES"] == "YES",
                          "Enable cloud QA explicitly on the two simulator installations.")
        return try launchCamera(fixture)
    }

    private func playCameraChallenge(in app: XCUIApplication, nickname: String, hand: String, reference: String) throws {
        app.buttons["challengeSide-" + reference].tap()
        selectParticipant(nickname, app, hand: hand)
        app.buttons["challengeStart"].tap()
        let start = app.buttons["startCameraCountdown"]
        XCTAssertTrue(start.waitForExistence(timeout: 10))
        start.tap()
        let score = app.staticTexts["favoriteTargetPercent"]
        XCTAssertTrue(score.waitForExistence(timeout: 360))
        XCTAssertTrue(score.label.contains("%"))
        let scrubber = app.sliders["matchOverlayScrubber"]
        XCTAssertTrue(scrubber.waitForExistence(timeout: 20))
        scrubber.adjust(toNormalizedSliderPosition: 0.65)
        let counter = try XCTUnwrap(scrubber.value as? String)
        app.buttons["favoriteComparisonOverlay"].tap()
        XCTAssertEqual(scrubber.value as? String, counter)
        let global = app.descendants(matching: .any)["favoriteCompetitionStanding"].firstMatch
        XCTAssertTrue(global.exists)
        capture("Captured swing against chosen Met")
        app.buttons["matchStoryBack"].tap()
        XCTAssertTrue(sharedStanding(nickname, app).waitForExistence(timeout: 35))
    }

    private func sharedStanding(_ nickname: String, _ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH 'competitionStanding-' AND label CONTAINS %@", nickname)).firstMatch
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

    private func selectParticipant(_ nickname: String, _ app: XCUIApplication, hand: String = "R") {
        let picker = app.buttons["challengeParticipantPicker"]
        let field = app.textFields["challengeNickname"]
        if !field.exists {
            XCTAssertTrue(picker.waitForExistence(timeout: 10))
            picker.tap()
            let existing = app.buttons[nickname]
            if existing.exists {
                existing.tap()
            } else {
                let add = app.buttons["challengeNewParticipant"]
                (add.exists ? add : app.buttons["Add player"]).tap()
                XCTAssertTrue(field.waitForExistence(timeout: 5))
            }
        }
        if field.exists {
            field.tap()
            field.typeText(nickname + "\n")
        }
        let chooseHand = app.buttons["challengeHand-" + hand]
        if chooseHand.exists {
            chooseHand.tap()
            app.buttons["challengeSavePlayer"].tap()
        }
        XCTAssertTrue(picker.label.contains(nickname))
    }

    private func capture(_ name: String) {
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    private func rotate(_ orientation: UIDeviceOrientation, app: XCUIApplication, control: XCUIElement) {
        XCUIDevice.shared.orientation = orientation
        // The model-layer frame changes first. Allow UIKit's screen rotation animation to finish.
        let settled = Date().addingTimeInterval(1)
        let condition = NSPredicate { _, _ in
            Date() >= settled && app.frame.width > app.frame.height && control.isHittable
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: condition, object: nil)],
                                      timeout: 6), .completed)
    }
}
