import XCTest
import UIKit
@testable import FanLab

@MainActor final class DetectionOverlayTests: XCTestCase {
    private func pose(people: Int = 1) -> PoseResult {
        let times = [0.13, 0.37, 0.71]
        var value = PoseResult(frames: times.enumerated().map { index, time in
            PoseFrame(time: time, points: ["nose": PosePoint(x: Double(index) / 2, y: 0.25, confidence: 0.9)], people: people)
        }, duration: 2, width: 1920, height: 1080, displayWidth: 1920, displayHeight: 1080, nominalFPS: 60,
            measuredFPS: 60, selectedCaptureMode: "Independent overlay test")
        value.batDetections = times.map { BatDetection(time: $0, tip: BatPoint(x: 0.8, y: 0.2, confidence: 0.9),
                                                     knob: BatPoint(x: 0.6, y: 0.4, confidence: 0.9), confidence: 0.8) }
        return value
    }
    func testExactDisplayedPTSUsesRawObservationAndNeverModelTimeOrPreviousFrame() throws {
        let actual = try XCTUnwrap(DetectionOverlay.observation(at: 0.37, pose: pose()))
        XCTAssertEqual(actual.frame.time, 0.37); XCTAssertEqual(actual.frame.points["nose"]?.x, 0.5)
        XCTAssertEqual(actual.bat?.time, 0.37)
        XCTAssertNil(DetectionOverlay.observation(at: 0.55, pose: pose()))
        XCTAssertNil(DetectionOverlay.observation(at: 0.24, pose: pose())) // model time after source origin subtraction
        XCTAssertNil(DetectionOverlay.observation(at: .nan, pose: pose()))
        XCTAssertNil(DetectionOverlay.observation(at: 0.37, pose: pose(people: 2)))
    }
    func testAspectFitMapsUprightImageInPortraitAndLandscapeWithoutStretching() {
        let wide = DetectionOverlay.imageRect(size: CGSize(width: 1920, height: 1080), bounds: CGRect(x: 0, y: 0, width: 400, height: 400))
        XCTAssertEqual(wide, CGRect(x: 0, y: 87.5, width: 400, height: 225))
        XCTAssertEqual(DetectionOverlay.map(x: 0.25, y: 0.75, into: wide), CGPoint(x: 100, y: 256.25))
        let tall = DetectionOverlay.imageRect(size: CGSize(width: 1080, height: 1920), bounds: CGRect(x: 10, y: 20, width: 400, height: 300))
        XCTAssertEqual(tall, CGRect(x: 125.625, y: 20, width: 168.75, height: 300))
    }
    func testMissingFramesClearOverlayAndResizeKeepsSameSourceTime() {
        let overlay = DetectionOverlayView(frame: CGRect(x: 0, y: 0, width: 400, height: 400))
        overlay.present(sourcePTS: 0.37, imageSize: CGSize(width: 1920, height: 1080), pose: pose())
        XCTAssertEqual(overlay.displayedSourcePTS, 0.37); XCTAssertEqual(overlay.displayedBodyPTS, 0.37); XCTAssertEqual(overlay.displayedBatPTS, 0.37)
        overlay.frame = CGRect(x: 0, y: 0, width: 600, height: 200); overlay.layoutIfNeeded()
        XCTAssertEqual(overlay.displayedBodyPTS, 0.37)
        XCTAssertEqual(overlay.fittedImageRect.height, 200, accuracy: 0.0001)
        overlay.present(sourcePTS: 0.55, imageSize: CGSize(width: 1920, height: 1080), pose: pose())
        XCTAssertNil(overlay.displayedBodyPTS); XCTAssertNil(overlay.displayedBatPTS)
        XCTAssertTrue(overlay.layer.sublayers!.compactMap { ($0 as? CAShapeLayer)?.path }.isEmpty)
    }
    func testConfidenceAndPartialBatDoNotCreateInvisibleEndpointsOrSegments() {
        var source = pose()
        source.batDetections = [BatDetection(time: 0.37, tip: BatPoint(x: 0.8, y: 0.2, confidence: 0.1),
                                            knob: BatPoint(x: 0.6, y: 0.4, confidence: 0.9), confidence: 0.8)]
        let overlay = DetectionOverlayView(frame: CGRect(x: 0, y: 0, width: 400, height: 400))
        overlay.present(sourcePTS: 0.37, imageSize: CGSize(width: 1920, height: 1080), pose: source)
        let shapes = overlay.layer.sublayers!.compactMap { $0 as? CAShapeLayer }
        XCTAssertNil(shapes[3].path); XCTAssertNil(shapes[4].path); XCTAssertNotNil(shapes[5].path)
        overlay.present(sourcePTS: 0.37, imageSize: CGSize(width: 1920, height: 1080), pose: pose(people: 0))
        XCTAssertTrue(shapes.allSatisfy { $0.path == nil })
    }
}
