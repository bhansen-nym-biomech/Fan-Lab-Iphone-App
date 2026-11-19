import XCTest
@testable import FanLab

final class ExposurePolicyTests: XCTestCase {
    private func reading(duration: Double = 0.001, iso: Float = 800, offset: Float = 0) -> ExposureReading {
        ExposureReading(timeFromRecordingStart: 0, durationSeconds: duration, iso: iso, targetOffsetEV: offset,
                        mode: "custom", adjusting: false, minimumFrameDurationSeconds: 1/60,
                        maximumFrameDurationSeconds: 1/60, focusMode: "continuous", lensPosition: 0.5, whiteBalanceMode: "continuous")
    }
    func testMeteredExposureTransfersToExactShutterAndClampsISO() throws {
        let result = try XCTUnwrap(ExposurePolicy.isoForFixedShutter(meteredISO: 200, meteredDuration: 0.004, minimum: 40, maximum: 1600))
        XCTAssertEqual(result.requested, 800); XCTAssertEqual(result.selected, 800)
        let dark = try XCTUnwrap(ExposurePolicy.isoForFixedShutter(meteredISO: 800, meteredDuration: 1/60, minimum: 40, maximum: 1600))
        XCTAssertGreaterThan(dark.requested, 1600); XCTAssertEqual(dark.selected, 1600)
        XCTAssertEqual(ExposurePolicy.targetDuration, 0.001)
    }
    func testUnsupportedBoundsAndInvalidMeteringCannotPromiseShutter() {
        XCTAssertTrue(ExposurePolicy.supportsTarget(minimum: 0.00001, maximum: 0.02))
        XCTAssertFalse(ExposurePolicy.supportsTarget(minimum: 0.002, maximum: 0.02))
        XCTAssertFalse(ExposurePolicy.supportsTarget(minimum: .nan, maximum: 0.02))
        XCTAssertNil(ExposurePolicy.isoForFixedShutter(meteredISO: .nan, meteredDuration: 0.001, minimum: 40, maximum: 1600))
    }
    func testActualReadbackRejectsLongExposureAndWrongISO() {
        XCTAssertTrue(ExposurePolicy.matchesTarget(duration: 0.001001, iso: 801, selectedISO: 800))
        XCTAssertFalse(ExposurePolicy.matchesTarget(duration: 1/60, iso: 800, selectedISO: 800))
        XCTAssertFalse(ExposurePolicy.matchesTarget(duration: 0.001, iso: 200, selectedISO: 800))
    }
    func testLowLightWarningDoesNotChangeShortShutterAndTelemetryRoundTrips() throws {
        let sample = reading(iso: 1600, offset: -1.4)
        XCTAssertTrue(ExposurePolicy.needsMoreLight(requestedISO: 1600, maximumISO: 1600, reading: sample))
        XCTAssertFalse(ExposurePolicy.needsMoreLight(requestedISO: 800, maximumISO: 1600, reading: reading()))
        let restored = try JSONDecoder().decode(ExposureReading.self, from: JSONEncoder().encode(sample))
        XCTAssertEqual(restored.durationSeconds, 0.001); XCTAssertEqual(restored.targetOffsetEV, -1.4)
    }
}
