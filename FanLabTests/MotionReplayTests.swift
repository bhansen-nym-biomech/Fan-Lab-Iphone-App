import XCTest
import simd
@testable import FanLab

final class MotionReplayTests: XCTestCase {
    func testFieldAxesPreserveHandednessAndVerticalDirection() {
        let firstBase = MotionSkeleton.scenePoint(SIMD3(1, 0, 0))
        let pitcher = MotionSkeleton.scenePoint(SIMD3(0, 1, 0))
        let up = MotionSkeleton.scenePoint(SIMD3(0, 0, 1))
        XCTAssertEqual(firstBase, SIMD3(1, 0, 0))
        XCTAssertEqual(pitcher, SIMD3(0, 0, -1))
        XCTAssertEqual(up, SIMD3(0, 1, 0))
        XCTAssertEqual(simd_dot(simd_cross(firstBase, pitcher), up), 1, accuracy: 0.00001)
    }

    func testTopologyHasOneConnectedAnatomicalChainWithAllHelperJoints() {
        XCTAssertEqual(MotionSkeleton.names.count, 26)
        XCTAssertEqual(MotionSkeleton.edges.count, 25)
        var reached: Set<Int> = [0]
        for _ in 0..<26 {
            for (start, end) in MotionSkeleton.edges {
                XCTAssertTrue((0..<26).contains(start) && (0..<26).contains(end))
                if reached.contains(start) { reached.insert(end) }
            }
        }
        XCTAssertEqual(reached, Set(0..<26))
        let named = Set(MotionSkeleton.edges.map { MotionSkeleton.names[$0.0] + ">" + MotionSkeleton.names[$0.1] })
        XCTAssertTrue(named.contains("LeftForearm>LeftWrist"))
        XCTAssertTrue(named.contains("RightShin>RightAnkle"))
        XCTAssertTrue(named.contains("JointRightThigh>RightThigh"))
        XCTAssertFalse(named.contains("LeftWrist>RightWrist"))
    }

    func testRenderingUsesNonuniformQueryTimesWithoutStretchingClipOrExtrapolating() throws {
        let times = [0.0, 0.04, 0.10]
        var positions = [Float](repeating: 0, count: times.count * 78)
        for frame in times.indices { for joint in 0..<26 {
            let offset = frame * 78 + joint * 3
            positions[offset] = Float(frame * 10)
            positions[offset + 1] = Float(frame * 20)
            positions[offset + 2] = Float(frame * 30)
        } }
        XCTAssertEqual(MotionSkeleton.points(at: 0.07, times: times, positions: positions)[0], SIMD3(15, 45, -30))
        XCTAssertEqual(MotionSkeleton.points(at: 2, times: times, positions: positions)[0], SIMD3(20, 60, -40))
        XCTAssertEqual(MotionSkeleton.points(at: -1, times: times, positions: positions)[0], .zero)
        XCTAssertTrue(MotionSkeleton.points(at: .nan, times: times, positions: positions).isEmpty)
        XCTAssertTrue(MotionSkeleton.points(at: 0, times: times, positions: []).isEmpty)
        let pair = try XCTUnwrap(MotionSkeleton.framePair(at: 0.04, times: times))
        XCTAssertEqual(pair.lower, 1); XCTAssertEqual(pair.fraction, 0)
    }

    func testOrbitHasFixedWorldUpForEveryYawPitchAndZoom() {
        var state = MotionCameraState()
        let target = SIMD3<Float>(0.3, 1.2, -0.1)
        for index in 0..<200 {
            state.orbit(horizontal: Float(index % 13 - 6) * 33, vertical: Float(index % 11 - 5) * 17)
            state.setZoom(Float(index % 25) / 10)
            let matrix = state.transform(target: target, radius: 1.3, aspect: 0.7)
            let right = SIMD3(matrix.columns.0.x, matrix.columns.0.y, matrix.columns.0.z)
            let up = SIMD3(matrix.columns.1.x, matrix.columns.1.y, matrix.columns.1.z)
            let back = SIMD3(matrix.columns.2.x, matrix.columns.2.y, matrix.columns.2.z)
            let position = SIMD3(matrix.columns.3.x, matrix.columns.3.y, matrix.columns.3.z)
            XCTAssertEqual(right.y, 0, accuracy: 0.000001)
            XCTAssertGreaterThan(up.y, 0)
            XCTAssertEqual(simd_determinant(simd_float3x3(columns: (right, up, back))), 1, accuracy: 0.00001)
            XCTAssertLessThan(simd_distance(simd_normalize(target - position), -back), 0.00001)
        }
    }

    @MainActor
    func testSeekAndStylePreserveCameraAndBodyCenter() throws {
        // Build simple moving hands around a stationary, non-origin torso.
        var positions = [Float](repeating: 0, count: 3 * 78)
        for frame in 0..<3 { for joint in 0..<26 {
            positions[frame * 78 + joint * 3] = joint == 9 ? Float(frame * 4) : 0.3
            positions[frame * 78 + joint * 3 + 1] = -0.1
            positions[frame * 78 + joint * 3 + 2] = joint == 3 ? 1.5 : 0.9
        } }
        let motion = ReconstructedMotion(times: [0, 0.6, 1.99], positions: positions, bases: [], embedding: [], battingSide: .right, inferenceSeconds: 0, modelLoadSeconds: 0, preparationSeconds: 0)
        let surface = MotionSceneSurface(motion: motion)
        surface.frame = CGRect(x: 0, y: 0, width: 360, height: 300); surface.layoutIfNeeded()
        surface.orbit(horizontal: 119, vertical: 72)
        let state = surface.orbitState, transform = surface.cameraTransform, center = surface.orbitTarget
        XCTAssertEqual(center.x, 0.3, accuracy: 0.00001)
        XCTAssertEqual(center.y, 1.11, accuracy: 0.00001)
        for time in [1.99, 0.7, 0.0, 1.1, 0.02] {
            for style in MotionVisualStyle.allCases {
                surface.render(at: time, reset: 0, style: style)
                XCTAssertEqual(surface.orbitState, state)
                XCTAssertEqual(surface.cameraTransform, transform)
                XCTAssertEqual(surface.orbitTarget, center)
                XCTAssertEqual(surface.displayedTime, time)
            }
        }
    }
}
