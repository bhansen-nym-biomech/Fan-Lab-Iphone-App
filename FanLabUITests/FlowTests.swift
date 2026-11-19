import XCTest

final class FlowTests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }
    @MainActor
    func testBothLandscapeDirectionsAndPortraitFollowPhysicalOrientation() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing"]
        app.launch()
        chooseSide(app)
        XCTAssertTrue(app.buttons["startButton"].waitForExistence(timeout: 10))
        for (orientation, expected) in [(UIDeviceOrientation.landscapeLeft, "landscapeRight:0:0"), (.landscapeRight, "landscapeLeft:180:0"), (.portrait, "portrait:90:0"), (.landscapeLeft, "landscapeRight:0:0")] {
            XCUIDevice.shared.orientation = orientation
            let valueMatches = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", expected), object: app.otherElements["cameraOrientation"])
            XCTAssertEqual(XCTWaiter.wait(for: [valueMatches], timeout: 8), .completed, expected)
            attach("Orientation " + expected, app: app)
        }
        app.terminate()
    }
    @MainActor
    func testBothHorizontalDirectionsWithPortraitInterfaceAndReplay() {
        for (gravity, expected) in [("--fixture-gravity-left", "portrait:0:90"), ("--fixture-gravity-right", "portrait:180:-90")] {
            XCUIDevice.shared.orientation = .portrait
            let app = XCUIApplication()
            app.launchArguments = ["--ui-testing", "--fixture-portrait-interface", gravity]
            app.launch()
        chooseSide(app)
            XCTAssertTrue(app.buttons["startButton"].waitForExistence(timeout: 10))
            let valueMatches = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", expected), object: app.otherElements["cameraOrientation"])
            XCTAssertEqual(XCTWaiter.wait(for: [valueMatches], timeout: 8), .completed)
            attach("Horizontal camera in portrait interface " + gravity, app: app)
            app.buttons["startButton"].tap()
            XCTAssertTrue(app.buttons["tryAgain"].waitForExistence(timeout: 60))
        waitForAutoplay(app)
            XCTAssertEqual(app.buttons["playPause"].value as? String, "Actual playback rate 0.25")
            XCTAssertTrue(app.descendants(matching: .any)["motionScene"].exists)
            attach("Horizontal replay in portrait interface " + gravity, app: app)
            app.terminate()
        }
    }
    @MainActor
    func testCountdownCaptureReplayAndRetry() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing"]
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        chooseSide(app)
        XCTAssertTrue(app.buttons["startButton"].waitForExistence(timeout: 10))
        attach("Immersive landscape camera", app: app)
        app.buttons["startButton"].tap()
        XCTAssertTrue(app.staticTexts["countdownNumber"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["settingsButton"].exists)
        XCTAssertTrue(app.staticTexts["recordingCue"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.buttons["tryAgain"].waitForExistence(timeout: 60))
        waitForAutoplay(app)
        XCTAssertEqual(app.buttons["playPause"].label, "Pause")
        XCTAssertEqual(app.buttons["playPause"].value as? String, "Actual playback rate 0.25")
        XCTAssertFalse(app.staticTexts["clipMetadata"].exists)
        attach("Immersive quarter-speed landscape replay", app: app)
        app.buttons["settingsButton"].tap()
        XCTAssertTrue(app.buttons["Joints"].waitForExistence(timeout: 5))
        app.buttons["settingsDone"].tap()
        XCTAssertEqual(app.buttons["playPause"].label, "Play", "Closing settings must not undo pause")
        app.sliders["scrubber"].adjust(toNormalizedSliderPosition: 0.5)
        let scene = app.descendants(matching: .any)["motionScene"]
        let video = app.descendants(matching: .any)["replayVideo"]
        XCTAssertTrue(scene.exists); XCTAssertTrue(video.exists)
        scene.swipeLeft()
        let camera = String((scene.value as? String ?? "").split(separator: ";").dropFirst().joined(separator: ";"))
        app.sliders["scrubber"].adjust(toNormalizedSliderPosition: 0.1)
        app.sliders["scrubber"].adjust(toNormalizedSliderPosition: 0.9)
        XCTAssertEqual(String((scene.value as? String ?? "").split(separator: ";").dropFirst().joined(separator: ";")), camera)
        app.buttons["settingsButton"].tap()
        app.buttons["Joints"].tap()
        app.buttons["settingsDone"].tap()
        XCTAssertEqual(String((scene.value as? String ?? "").split(separator: ";").dropFirst().joined(separator: ";")), camera)
        XCTAssertEqual(app.buttons["playPause"].label, "Play")
        attach("Landscape comparison Joints", app: app)
        app.buttons["settingsButton"].tap()
        app.buttons["KinaTrax"].tap()
        app.buttons["resetViewpoint"].tap()
        attach("Landscape comparison KinaTrax", app: app)
        XCUIDevice.shared.orientation = .portrait
        waitForStackedReplay(app)
        attach("Portrait comparison Skeleton", app: app)
        app.buttons["tryAgain"].tap()
        XCTAssertTrue(app.buttons["startButton"].waitForExistence(timeout: 10))
        app.buttons["settingsButton"].tap()
        app.buttons["battingSideL"].tap()
        app.buttons["settingsDone"].tap()
        XCTAssertEqual(app.staticTexts["battingSideLabel"].label, "Batting left")
        app.terminate()
    }
    @MainActor
    func testRecordedVideoBatComparison() throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Uses an explicitly seeded local validation video in the simulator.")
        #else
        let app = XCUIApplication()
        app.launchArguments = ["--ui-testing", "--fixture-recorded-video", "--fixture-preprocessed"]
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        XCTAssertTrue(app.buttons["battingSideL"].waitForExistence(timeout: 10))
        app.buttons["battingSideL"].tap()
        app.buttons["startButton"].tap()
        XCTAssertTrue(app.buttons["tryAgain"].waitForExistence(timeout: 180))
        waitForAutoplay(app)
        app.buttons["settingsButton"].tap()
        app.buttons["KinaTrax"].tap()
        attach("Recorded video bat processing metadata", app: app)
        app.buttons["settingsDone"].tap()
        app.sliders["scrubber"].adjust(toNormalizedSliderPosition: 0.5)
        let middleFrame = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let video = app.descendants(matching: .any)["replayVideo"].value as? String ?? ""
            let scene = app.descendants(matching: .any)["motionScene"].value as? String ?? ""
            let source = Double(video.components(separatedBy: ";")[0].replacingOccurrences(of: "Source PTS ", with: ""))
            let pose = Double(scene.components(separatedBy: ";")[0].replacingOccurrences(of: "Pose ", with: ""))
            guard let source, let pose else { return false }
            let observed = Double(video.components(separatedBy: ";").last?.replacingOccurrences(of: " 2D observation ", with: "") ?? "")
            return source > 0.8 && source < 1.2 && abs(source - pose) < 0.001 && observed.map { abs($0 - source) < 0.001 } == true
        }, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [middleFrame], timeout: 10), .completed)
        attach("Real video raw 2D and genuine KinaTrax meshes", app: app)
        app.buttons["settingsButton"].tap()
        app.buttons["Joints"].tap()
        app.buttons["settingsDone"].tap()
        attach("Real recorded video comparison Joints and estimated bat", app: app)
        XCUIDevice.shared.orientation = .portrait
        waitForStackedReplay(app)
        attach("Real recorded video portrait comparison", app: app)
        app.terminate()
        #endif
    }
    @MainActor
    func testPhysicalCameraFlow() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires a physical iPhone. Exclude this test from simulator runs.")
        #else
        let app = XCUIApplication()
        addUIInterruptionMonitor(withDescription: "Camera permission") { alert in
            if alert.buttons["Allow"].exists { alert.buttons["Allow"].tap(); return true }
            return false
        }
        app.launch()
        chooseSide(app)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        if springboard.alerts.buttons["Allow"].waitForExistence(timeout: 5) { springboard.alerts.buttons["Allow"].tap() }
        XCTAssertTrue(app.buttons["startButton"].waitForExistence(timeout: 20))
        attach("Physical immersive camera", app: app)
        app.buttons["startButton"].tap()
        XCTAssertTrue(app.staticTexts["recordingCue"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["tryAgain"].waitForExistence(timeout: 60))
        waitForAutoplay(app)
        XCTAssertEqual(app.buttons["playPause"].label, "Pause")
        XCTAssertEqual(app.buttons["playPause"].value as? String, "Actual playback rate 0.25")
        XCTAssertFalse(app.staticTexts["clipMetadata"].exists)
        attach("Physical immersive automatic quarter-speed replay", app: app)
        app.buttons["settingsButton"].tap()
        for _ in 0..<3 where !app.staticTexts["clipMetadata"].exists { app.swipeUp() }
        XCTAssertTrue(app.staticTexts["clipMetadata"].label.contains("2.00 s"))
        attach("Physical clip metadata in settings", app: app)
        app.buttons["settingsDone"].tap()
        #endif
    }
    @MainActor
    private func waitForStackedReplay(_ app: XCUIApplication) {
        let stacked = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let video = app.descendants(matching: .any)["replayVideo"].frame
            let scene = app.descendants(matching: .any)["motionScene"].frame
            let screen = app.frame
            return video.width > 100 && scene.width > 100 && video.height > 100 && scene.height > 100
                && abs(video.minX - scene.minX) < 4 && video.maxY < scene.minY
                && scene.maxY <= screen.maxY && scene.maxX <= screen.maxX
        }, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [stacked], timeout: 10), .completed)
    }
    @MainActor
    private func waitForAutoplay(_ app: XCUIApplication) {
        let started = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Actual playback rate 0.25"), object: app.buttons["playPause"])
        XCTAssertEqual(XCTWaiter.wait(for: [started], timeout: 10), .completed, "Autoplay waits for the first attached SceneKit render")
    }
    @MainActor
    private func chooseSide(_ app: XCUIApplication) {
        if app.buttons["battingSideR"].waitForExistence(timeout: 10) {
            XCTAssertFalse(app.buttons["startButton"].exists, "First-use capture needs an explicit side")
            app.buttons["battingSideR"].tap()
        }
    }
    @MainActor
    private func attach(_ name: String, app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
}
