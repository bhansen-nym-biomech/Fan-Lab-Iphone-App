import simd
import XCTest

final class RigidBatTrackTests: XCTestCase {
    func testMedianPreservesKnobAndDirectionWithOutlier() throws {
        let raw: [Float] = [0, 1, 2, 1, 1, 2,
                            7, 8, 9, 7, 10, 9,
                            4, 5, 6, 4, 5, -94]
        let bat = try RigidBatTrack(positions: raw)
        XCTAssertEqual(bat.length, 2)
        XCTAssertEqual(bat.positions, [0, 1, 2, 2, 1, 2,
                                       7, 8, 9, 7, 10, 9,
                                       4, 5, 6, 4, 5, 4])
    }

    func testEvenMedianWithCoincidentEndpoints() throws {
        let bat = try RigidBatTrack(positions: [1, 2, 3, 1, 2, 3,
                                               0, 0, 0, 0, 2, 0,
                                               2, 4, 6, 2, 4, 6,
                                               0, 0, 0, 0, 0, -4])
        XCTAssertEqual(bat.length, 3)
        XCTAssertEqual(bat.positions, [1, 2, 3, 1, 5, 3,
                                       0, 0, 0, 0, 3, 0,
                                       2, 4, 6, 2, 7, 6,
                                       0, 0, 0, 0, 0, -3])
    }

    func testRotatingAndAntiparallelScrubSamplesStayRigid() throws {
        let bat = try RigidBatTrack(positions: [0, 0, 0, 0, 2, 0,
                                               2, 0, 0, 4, 0, 0,
                                               4, 0, 0, 2, 0, 0])
        for low in 0..<2 {
            for fraction: Float in [0, 0.25, 0.5, 0.75, 1] {
                let pose = bat.sample(low: low, high: low + 1, fraction: fraction)
                XCTAssertEqual(pose.knob, SIMD3(2 * (Float(low) + fraction), 0, 0))
                XCTAssertEqual(simd_distance(pose.knob, pose.tip), 2, accuracy: 1e-6)
            }
        }
    }

    func testAbsentDirectionsYieldNoBatAndInvalidDataIsRejected() throws {
        let bat = try RigidBatTrack(positions: [1, 2, 3, 1, 2, 3, 3, 4, 5, 3, 4, 5])
        XCTAssertEqual(bat.length, 0)
        let pose = bat.sample(low: 0, high: 1, fraction: 0.5)
        XCTAssertEqual(pose.knob, SIMD3(2, 3, 4))
        XCTAssertEqual(pose.tip, pose.knob)
        XCTAssertThrowsError(try RigidBatTrack(positions: []))
        XCTAssertThrowsError(try RigidBatTrack(positions: [0, 0, 0]))
        XCTAssertThrowsError(try RigidBatTrack(positions: [.nan, 0, 0, 0, 0, 0]))
        XCTAssertThrowsError(try RigidBatTrack(positions: [0, 0, 0, 0, .infinity, 0]))
    }
}
