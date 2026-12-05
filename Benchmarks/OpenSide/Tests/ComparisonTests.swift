import UIKit
import XCTest

final class ComparisonTests: XCTestCase {
    func testComparisonPlaybackAndOrbit() throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        let input = try XCTUnwrap(environment["MATCH_TEST_INPUT"])
        if input.hasPrefix("skip: ") { throw XCTSkip(String(input.dropFirst(6))) }
        let app = XCUIApplication(bundleIdentifier: try XCTUnwrap(environment["MATCH_TEST_APP_ID"]))
        app.launchArguments = ["-swingMatchEnabled", "YES"]
        app.launch()

        let library = app.buttons["swingLibraryButton"]
        XCTAssertTrue(library.waitForExistence(timeout: 15))
        library.tap()
        let settings = app.buttons["operatorSettingsButton"]
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        settings.tap()
        let diagnostics = app.buttons["Benchmark diagnostics"]
        XCTAssertTrue(diagnostics.waitForExistence(timeout: 15))
        diagnostics.tap()
        app.buttons["Edit username"].tap()
        let nameField = app.alerts.textFields.firstMatch
        XCTAssertTrue(nameField.waitForExistence(timeout: 5))
        nameField.tap()
        if let old = nameField.value as? String, old != nameField.placeholderValue, !old.isEmpty {
            nameField.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count))
        }
        nameField.typeText("replay-tester")
        app.alerts.buttons["Save"].tap()
        app.terminate()
        app.launchArguments += input == "last-swing" ? ["-last-swing"] : ["-benchmark", input]
        app.launch()

        let spin = app.buttons["skipMatchSpin"]
        XCTAssertTrue(spin.waitForExistence(timeout: 90), "Expected the saved or bundled swing to reach matching.")
        let back = app.buttons["matchStoryBack"]
        let progress = app.descendants(matching: .any)["matchStoryProgress"]
        let complete = app.buttons["completeSwingMatch"]
        XCTAssertTrue(back.exists)
        XCTAssertLessThan(back.frame.midX, app.frame.minX + app.frame.width * 0.2)
        XCTAssertLessThan(back.frame.midY, app.frame.minY + app.frame.height * 0.3)
        XCTAssertFalse(complete.exists)
        spin.tap()
        let result = app.descendants(matching: .any)["matchWinner"]
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        XCTAssertTrue((progress.value as? String)?.hasPrefix("2 of 5") == true)
        let revealed = result.label
        back.tap()
        XCTAssertTrue(spin.waitForExistence(timeout: 5))
        XCTAssertTrue(waitForStep(1, on: progress))
        spin.tap()
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        app.buttons["skipMatchReveal"].tap()
        let header = app.staticTexts["matchOverlayUsername"]
        XCTAssertTrue(header.waitForExistence(timeout: 5))
        XCTAssertEqual(header.label, "replay-tester")
        let player = app.staticTexts["matchOverlayPlayerName"]
        let score = app.staticTexts["matchOverlayPercent"]
        XCTAssertFalse(player.label.isEmpty)
        XCTAssertFalse(score.label.isEmpty)
        XCTAssertTrue(revealed.contains(player.label) && revealed.contains(score.label))
        XCTAssertLessThan(header.frame.midX, player.frame.midX)
        let crest = app.descendants(matching: .any)["matchHeaderLogo"]
        XCTAssertTrue(crest.exists)
        XCTAssertEqual(crest.frame.midX, app.frame.midX, accuracy: 2)

        let stage = app.descendants(matching: .any)["matchCarouselStage"]
        let toggle = app.buttons["toggle3DOverlay"]
        XCTAssertFalse(app.buttons["restartMatchReel"].exists)
        XCTAssertFalse(app.buttons["closeMatchReel"].exists)
        XCTAssertTrue(waitForStep(4, on: progress))
        XCTAssertTrue(stage.label.contains("overlaid"))
        XCTAssertFalse(complete.exists)
        XCTAssertTrue(waitForStep(5, on: progress))
        XCTAssertTrue(toggle.exists)
        XCTAssertTrue(stage.label.contains("on the left"))
        XCTAssertEqual(toggle.frame.midX, stage.frame.midX, accuracy: 12)
        XCTAssertEqual(toggle.frame.midY, stage.frame.midY, accuracy: 15)
        XCTAssertTrue(complete.waitForExistence(timeout: 20))
        XCTAssertGreaterThan(complete.frame.midX, app.frame.minX + 0.70 * app.frame.width)
        XCTAssertGreaterThan(complete.frame.midY, app.frame.minY + 0.65 * app.frame.height)
        let tap = stage.coordinate(withNormalizedOffset: CGVector(dx: 0.33, dy: 0.42))
        let slider = app.sliders["matchOverlayScrubber"]
        let playback = app.buttons["pauseMatchOverlay"]
        XCTAssertFalse(slider.exists)
        tap.tap()
        XCTAssertTrue(slider.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(slider.frame.midY, header.frame.maxY)
        playback.tap()
        XCTAssertEqual(playback.label, "Play swing comparison")
        slider.adjust(toNormalizedSliderPosition: 0.2)
        let early = try time(slider)
        slider.adjust(toNormalizedSliderPosition: 0.73)
        let paused = try time(slider)
        XCTAssertGreaterThan(paused.seconds, early.seconds)
        let front = try pixels(stage)
        let splitEvidence = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        splitEvidence.name = "Side by side · user on left, match on right"
        splitEvidence.lifetime = .keepAlways
        add(splitEvidence)
        toggle.tap()
        XCTAssertTrue(stage.label.contains("overlaid"))
        XCTAssertTrue(complete.exists)
        waitForToggle(toggle, centered: false, in: stage)
        let overlayEvidence = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        overlayEvidence.name = "Aligned overlay at the same frame"
        overlayEvidence.lifetime = .keepAlways
        add(overlayEvidence)
        XCTAssertGreaterThan(changed(front, try pixels(stage)), 0.04)
        XCTAssertEqual(try time(slider).seconds, paused.seconds)
        toggle.tap()
        waitForToggle(toggle, centered: true, in: stage)
        XCTAssertTrue(stage.label.contains("on the left"))
        XCTAssertEqual(try time(slider).seconds, paused.seconds)
        waitForScene(front, in: stage)
        let start = stage.coordinate(withNormalizedOffset: CGVector(dx: 0.36, dy: 0.46))
        let end = stage.coordinate(withNormalizedOffset: CGVector(dx: 0.68, dy: 0.56))
        start.press(forDuration: 0.07, thenDragTo: end)
        let orbited = try pixels(stage)
        XCTAssertGreaterThan(changed(front, orbited), 0.005, "Orbit should change the rendered stage.")
        toggle.tap()
        waitForToggle(toggle, centered: false, in: stage)
        toggle.tap()
        waitForToggle(toggle, centered: true, in: stage)
        waitForScene(orbited, in: stage)
        // XCTest pinches at the scene's center, where split mode has its overlay button.
        toggle.tap()
        waitForToggle(toggle, centered: false, in: stage)
        let beforeZoom = try pixels(stage)
        stage.pinch(withScale: 1.45, velocity: 1.3)
        XCTAssertGreaterThan(changed(beforeZoom, try pixels(stage)), 0.005)
        toggle.tap()
        waitForToggle(toggle, centered: true, in: stage)
        XCTAssertGreaterThan(changed(orbited, try pixels(stage)), 0.005, "Zoom should carry back to split view.")
        app.buttons["resetMatchOrbit"].tap()
        waitForScene(front, in: stage)
        XCTAssertEqual(try time(slider).seconds, paused.seconds, "Camera movement should preserve the paused frame.")
        let evidence = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        evidence.name = "Paused swing comparison"
        evidence.lifetime = .keepAlways
        add(evidence)

        playback.tap()
        slider.adjust(toNormalizedSliderPosition: 0.15)
        try assertPlaying(slider, playback: playback)
        let current = try time(slider)
        let thumb = slider.coordinate(withNormalizedOffset: CGVector(dx: current.seconds / current.duration, dy: 0.5))
        thumb.press(forDuration: 0.08, thenDragTo: slider.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)))
        try assertPlaying(slider, playback: playback)
        playback.tap()
        tap.tap()
        XCTAssertFalse(slider.exists)
        tap.tap()
        XCTAssertTrue(slider.waitForExistence(timeout: 4))
        XCTAssertEqual(playback.label, "Play swing comparison")
        back.tap()
        XCTAssertTrue(waitForStep(4, on: progress))
        XCTAssertFalse(complete.exists)
        back.tap()
        XCTAssertTrue(waitForStep(3, on: progress))
        back.tap()
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        back.tap()
        XCTAssertTrue(spin.waitForExistence(timeout: 5))
        back.tap()
        XCTAssertTrue(app.staticTexts["intro3DStage"].waitForExistence(timeout: 5))
    }

    private func waitForStep(_ step: Int, on progress: XCUIElement) -> Bool {
        let predicate = NSPredicate(format: "value BEGINSWITH %@", "\(step) of 5")
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: progress)
        return XCTWaiter.wait(for: [expectation], timeout: 18) == .completed
    }

    private func waitForToggle(_ toggle: XCUIElement, centered: Bool, in stage: XCUIElement) {
        let bounds = stage.frame
        let position = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let control = toggle.frame
            if centered {
                return abs(control.midX - bounds.midX) < 2 && abs(control.midY - bounds.midY) < 2
            }
            return control.midX < bounds.minX + bounds.width * 0.2
                && control.midY > bounds.minY + bounds.height * 0.8
        }, object: toggle)
        XCTAssertEqual(XCTWaiter.wait(for: [position], timeout: 5), .completed)
    }

    private func waitForScene(_ expected: [UInt8], in stage: XCUIElement) {
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let rendered = try? self.pixels(stage) else { return false }
            return self.changed(expected, rendered) < 0.005
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 5), .completed,
                       "Restoring the split view or camera should reproduce the paused scene.")
    }

    private func time(_ slider: XCUIElement) throws -> (seconds: Double, duration: Double) {
        let values = try XCTUnwrap(slider.value as? String).split(separator: " ").compactMap { Double($0) }
        XCTAssertEqual(values.count, 2)
        let duration = try XCTUnwrap(values.last)
        XCTAssertGreaterThan(duration, 0)
        return (try XCTUnwrap(values.first), duration)
    }

    private func assertPlaying(_ slider: XCUIElement, playback: XCUIElement) throws {
        XCTAssertEqual(playback.label, "Pause swing comparison")
        let start = try time(slider).seconds
        let advancing = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let values = try? self.time(slider) else { return false }
            return abs(values.seconds - start) > 0.04
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [advancing], timeout: 5), .completed,
                       "The comparison clock must advance after the seek gesture finishes.")
    }

    // Compare the scene pixels so an inert camera gesture cannot pass through UI state alone.
    private func pixels(_ stage: XCUIElement) throws -> [UInt8] {
        let image = try XCTUnwrap(stage.screenshot().image.cgImage)
        let width = 160, height = 90
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        try buffer.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return buffer
    }

    private func changed(_ first: [UInt8], _ second: [UInt8]) -> Double {
        let pixels = first.count / 4
        let differing = stride(from: 0, to: first.count, by: 4).filter { index in
            (0..<3).contains { abs(Int(first[index + $0]) - Int(second[index + $0])) > 18 }
        }
        return Double(differing.count) / Double(pixels)
    }
}
