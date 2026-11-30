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
        spin.tap()
        let result = app.descendants(matching: .any)["matchWinner"]
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        let revealed = result.label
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

        let stage = app.descendants(matching: .any)["matchCarouselStage"]
        let toggle = app.buttons["toggle3DOverlay"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        let overlayPreview = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "overlaid"), object: stage)
        XCTAssertEqual(XCTWaiter.wait(for: [overlayPreview], timeout: 12), .completed)
        let splitFinal = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "on the left"), object: stage)
        XCTAssertEqual(XCTWaiter.wait(for: [splitFinal], timeout: 12), .completed)
        let tap = stage.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.44))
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
        let overlayEvidence = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        overlayEvidence.name = "Aligned overlay at the same frame"
        overlayEvidence.lifetime = .keepAlways
        add(overlayEvidence)
        XCTAssertGreaterThan(changed(front, try pixels(stage)), 0.04)
        XCTAssertEqual(try time(slider).seconds, paused.seconds)
        toggle.tap()
        XCTAssertTrue(stage.label.contains("on the left"))
        XCTAssertEqual(try time(slider).seconds, paused.seconds)
        XCTAssertLessThan(changed(front, try pixels(stage)), 0.005)
        let start = stage.coordinate(withNormalizedOffset: CGVector(dx: 0.36, dy: 0.46))
        let end = stage.coordinate(withNormalizedOffset: CGVector(dx: 0.68, dy: 0.56))
        start.press(forDuration: 0.07, thenDragTo: end)
        let orbited = try pixels(stage)
        XCTAssertGreaterThan(changed(front, orbited), 0.005, "Orbit should change the rendered stage.")
        toggle.tap()
        toggle.tap()
        XCTAssertLessThan(changed(orbited, try pixels(stage)), 0.005, "Switching views must preserve the orbit.")
        stage.pinch(withScale: 1.45, velocity: 1.3)
        XCTAssertGreaterThan(changed(orbited, try pixels(stage)), 0.005)
        app.buttons["resetMatchOrbit"].tap()
        XCTAssertLessThan(changed(front, try pixels(stage)), 0.005)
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
        app.buttons["restartMatchReel"].tap()
        XCTAssertTrue(spin.waitForExistence(timeout: 15))
        app.buttons["closeMatchReel"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["benchmark3DReplay"].waitForExistence(timeout: 8))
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
