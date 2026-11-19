import XCTest
import simd
@testable import FanLab

final class BatGeometryTests: XCTestCase {
    func testKnownCameraPreservesMeasuredEndpointsRigidLengthAndActualPTS() throws {
        let fixture = makeFixture(side: .right)
        let track = BatGeometry.reconstruct(detections: fixture.detections, pose: fixture.pose, motion: fixture.motion)
        let camera = try XCTUnwrap(track.camera), length = try XCTUnwrap(track.length)
        XCTAssertLessThan(try XCTUnwrap(track.fitRMSE), 0.00001)
        XCTAssertEqual(simd_dot(simd_cross(camera.horizontal, camera.vertical), camera.depth), 1, accuracy: 0.000001)
        XCTAssertEqual(track.sourceTimeOrigin, 37.5)
        XCTAssertEqual(track.frames.count, fixture.detections.count)
        for (index, frame) in track.frames.enumerated() {
            let tip = try XCTUnwrap(frame.tip), knob = try XCTUnwrap(frame.knob)
            XCTAssertEqual(simd_distance(tip, knob), length, accuracy: 0.000001)
            XCTAssertEqual(frame.time, fixture.times[index], accuracy: 0.0000001)
            XCTAssertLessThan(try XCTUnwrap(frame.residual), BatGeometry.maximumBatRMSE)
        }
        // Boundary frames are not smoothed: the 2D knob must remain exactly at
        // its observed coordinate, not be snapped to a nearby body wrist.
        let projected = camera.project(SIMD3<Double>(try XCTUnwrap(track.frames[0].knob)))
        let observed = try XCTUnwrap(fixture.detections[0].knob)
        XCTAssertEqual(projected.x, observed.x * 1.5, accuracy: 0.000001)
        XCTAssertEqual(projected.y, observed.y, accuracy: 0.000001)
        let wrist = try XCTUnwrap(fixture.pose.frames[0].points["right_wrist"])
        XCTAssertGreaterThan(abs(projected.x - wrist.x * 1.5), 0.004)
    }

    func testBatEndpointsAreNotSwappedOrMirroredForLeftHandedDeclaration() throws {
        let right = makeFixture(side: .right), left = makeFixture(side: .left)
        let a = BatGeometry.reconstruct(detections: right.detections, pose: right.pose, motion: right.motion)
        let b = BatGeometry.reconstruct(detections: left.detections, pose: left.pose, motion: left.motion)
        for (first, second) in zip(a.frames, b.frames) {
            XCTAssertLessThan(simd_distance(try XCTUnwrap(first.tip), try XCTUnwrap(second.tip)), 0.000001)
            XCTAssertLessThan(simd_distance(try XCTUnwrap(first.knob), try XCTUnwrap(second.knob)), 0.000001)
        }
        XCTAssertEqual(b.raw[0].tip?.x, left.detections[0].tip?.x)
        XCTAssertEqual(b.raw[0].knob?.x, left.detections[0].knob?.x)
    }

    func testMissingLowConfidenceOutOfFrameAndUnassociatedDetectionsRemainGaps() {
        let fixture = makeFixture(side: .right)
        let detections = fixture.detections.enumerated().map { index, value in
            switch index {
            case 1: return BatDetection(time: value.time, tip: nil, knob: nil, confidence: 0)
            case 2: return BatDetection(time: value.time, tip: BatPoint(x: value.tip!.x, y: value.tip!.y, confidence: 0.1), knob: value.knob, confidence: 1)
            case 3: return BatDetection(time: value.time, tip: value.tip, knob: BatPoint(x: 0.95, y: 0.95, confidence: 1), confidence: 1)
            case 4: return BatDetection(time: value.time, tip: BatPoint(x: 1.1, y: 0.2, confidence: 1), knob: value.knob, confidence: 1)
            default: return value
            }
        }
        let track = BatGeometry.reconstruct(detections: detections, pose: fixture.pose, motion: fixture.motion)
        for index in 1...4 { XCTAssertNil(track.frames[index].tip); XCTAssertNil(track.frames[index].knob) }
        XCTAssertNotNil(track.frames[0].tip)
        XCTAssertNotNil(track.frames[5].tip)
        XCTAssertTrue(track.frames[3].status.contains("associated"))
    }

    func testPoorWholeClipCameraFitRejectsBatInsteadOfInventingDepth() {
        let fixture = makeFixture(side: .right)
        let names = MotionContract.inputNames
        let frames = fixture.pose.frames.enumerated().map { frameIndex, frame in
            var points = frame.points
            for (joint, name) in names.enumerated() {
                let p = points[name]!
                let dx = ((joint * 7 + frameIndex * 3) % 5 - 2)
                let dy = ((joint * 3 + frameIndex * 7) % 5 - 2)
                points[name] = PosePoint(x: min(0.98, max(0.02, p.x + Double(dx) * 0.085)),
                                         y: min(0.98, max(0.02, p.y + Double(dy) * 0.085)), confidence: 1)
            }
            return PoseFrame(time: frame.time, points: points, people: 1)
        }
        let pose = PoseResult(frames: frames, duration: 2, width: 1500, height: 1000, displayWidth: 1500, displayHeight: 1000,
                              nominalFPS: 60, measuredFPS: 60, selectedCaptureMode: "test")
        let track = BatGeometry.reconstruct(detections: fixture.detections, pose: pose, motion: fixture.motion)
        XCTAssertTrue(track.frames.allSatisfy { $0.tip == nil && $0.knob == nil })
        XCTAssertTrue(track.note.contains("projection did not fit"))
    }

    func testCrossingOrOccludedObservedWristsDoNotSwitchThePredictedDepthAnchor() throws {
        let fixture = makeFixture(side: .right)
        let cameraDepth = simd_cross(simd_normalize(SIMD3<Double>(0.94, 0.34, 0)), SIMD3<Double>(0, 0, -1))
        var positions = fixture.motion.positions
        for frame in fixture.times.indices {
            for (joint, sign) in [(9, 1.0), (14, -1.0)] {
                for axis in 0..<3 { positions[frame * 78 + joint * 3 + axis] += Float(cameraDepth[axis] * sign * 0.35) }
            }
        }
        let motion = replacingPositions(positions, in: fixture.motion)
        let detections = fixture.detections.enumerated().map { index, detection in
            let name = index.isMultiple(of: 2) ? "left_wrist" : "right_wrist"
            let wrist = fixture.pose.frames[index].points[name]!
            let knob = BatPoint(x: wrist.x + 0.004, y: wrist.y, confidence: 0.95)
            let dx = knob.x - detection.knob!.x, dy = knob.y - detection.knob!.y
            let tip = BatPoint(x: detection.tip!.x + dx, y: detection.tip!.y + dy, confidence: 0.95)
            return BatDetection(time: detection.time, tip: tip, knob: knob, confidence: 0.95)
        }
        let occluded = fixture.pose.frames.enumerated().map { index, frame in
            var points = frame.points
            // Remove the closest wrist, leaving the other wrist visibly nearby.
            points.removeValue(forKey: index.isMultiple(of: 2) ? "left_wrist" : "right_wrist")
            return PoseFrame(time: frame.time, points: points, people: 1)
        }
        let occludedPose = PoseResult(frames: occluded, duration: 2, width: 1500, height: 1000, displayWidth: 1500, displayHeight: 1000,
                                      nominalFPS: 60, measuredFPS: 60, selectedCaptureMode: "test")
        let bothVisible = BatGeometry.reconstruct(detections: detections, pose: fixture.pose, motion: motion)
        let oneVisible = BatGeometry.reconstruct(detections: detections, pose: occludedPose, motion: motion)
        for (a, b) in zip(bothVisible.frames, oneVisible.frames) {
            let first = try XCTUnwrap(a.knob), second = try XCTUnwrap(b.knob)
            XCTAssertLessThan(simd_distance(first, second), 0.00002, "Visibility must not select a different 3D wrist depth")
        }
    }

    func testBodyRelativeDepthTeleportIsRejectedEvenWithPerfect2DReprojection() {
        let fixture = makeFixture(side: .right)
        let cameraDepth = simd_cross(simd_normalize(SIMD3<Double>(0.94, 0.34, 0)), SIMD3<Double>(0, 0, -1))
        var positions = fixture.motion.positions
        for joint in [9, 14] { for axis in 0..<3 {
            positions[3 * 78 + joint * 3 + axis] += Float(cameraDepth[axis] * 0.8)
        } }
        let motion = replacingPositions(positions, in: fixture.motion)
        let track = BatGeometry.reconstruct(detections: fixture.detections, pose: fixture.pose, motion: motion)
        XCTAssertNil(track.frames[3].knob)
        XCTAssertTrue(track.frames[3].status.contains("depth or translation jump"))
        XCTAssertNotNil(track.frames[2].knob)
        XCTAssertNotNil(track.frames[4].knob)
    }

    func testSymmetricSmoothingHasNoLinearMotionPhaseShiftAndDoesNotFillGaps() throws {
        let times = [0.0, 0.009, 0.027, 0.045, 0.060, 0.079]
        let length: Float = 0.6, direction = SIMD3<Float>(0.6, 0.8, 0)
        func frame(_ time: Double) -> Bat3DFrame {
            let center = SIMD3<Float>(Float(time) * 2, -Float(time) * 0.4, Float(time) * 0.1)
            return Bat3DFrame(time: time, tip: center + direction * length / 2, knob: center - direction * length / 2, residual: 0, status: "test")
        }
        let raw = times.map(frame), smooth = BatGeometry.smoothTracked(raw, length: length)
        for (before, after) in zip(raw, smooth) {
            XCTAssertLessThan(simd_distance(try XCTUnwrap(before.tip), try XCTUnwrap(after.tip)), 0.000001)
            XCTAssertEqual(simd_distance(try XCTUnwrap(after.tip), try XCTUnwrap(after.knob)), length, accuracy: 0.000001)
        }
        var withGap = raw
        withGap[2].tip = nil; withGap[2].knob = nil
        withGap.append(frame(0.25))
        let gapped = BatGeometry.smoothTracked(withGap, length: length)
        XCTAssertNil(gapped[2].tip); XCTAssertNil(gapped[2].knob)
        XCTAssertEqual(gapped.last?.tip, withGap.last?.tip)
        XCTAssertEqual(gapped.count, withGap.count)
        XCTAssertEqual(gapped.map(\.time), withGap.map(\.time))
    }

    private func replacingPositions(_ positions: [Float], in motion: ReconstructedMotion) -> ReconstructedMotion {
        ReconstructedMotion(sourceTimeOrigin: motion.sourceTimeOrigin, times: motion.times, positions: positions,
                            bases: motion.bases, embedding: motion.embedding, battingSide: motion.battingSide,
                            inferenceSeconds: 0, modelLoadSeconds: 0, preparationSeconds: 0)
    }

    private func makeFixture(side: BattingSide) -> (pose: PoseResult, motion: ReconstructedMotion, detections: [BatDetection], times: [Double]) {
        let times = [0.0, 0.012, 0.029, 0.048, 0.064, 0.081, 0.099]
        let origin = 37.5
        let horizontal = simd_normalize(SIMD3<Double>(0.94, 0.34, 0)), vertical = SIMD3<Double>(0, 0, -1)
        let camera = BatCameraFit(horizontal: horizontal, vertical: vertical, depth: simd_cross(horizontal, vertical), scale: 0.46,
                                  translation: SIMD2(0.75, 0.52), rmse: 0, correspondenceCount: 0)
        let joints = [7, 12, 8, 13, 9, 14, 17, 22, 18, 23, 19, 24]
        var base = [SIMD3<Double>](repeating: .zero, count: 26)
        base[2] = SIMD3(0, 0, 0.22); base[3] = SIMD3(0, 0, 0.43); base[4] = base[3]; base[5] = SIMD3(0, 0.02, 0.54)
        base[7] = SIMD3(-0.18, 0.04, 0.38); base[12] = SIMD3(0.18, -0.03, 0.39)
        base[8] = SIMD3(-0.29, 0.12, 0.24); base[13] = SIMD3(0.29, -0.12, 0.24)
        base[9] = SIMD3(0.05, 0.04, 0.17); base[14] = SIMD3(0.10, -0.02, 0.20)
        base[17] = SIMD3(-0.10, 0.04, 0); base[22] = SIMD3(0.10, -0.04, 0)
        base[18] = SIMD3(-0.15, 0.09, -0.39); base[23] = SIMD3(0.14, -0.06, -0.37)
        base[19] = SIMD3(-0.18, 0.04, -0.76); base[24] = SIMD3(0.18, -0.05, -0.75)
        base[20] = base[19] + SIMD3(0, 0.13, 0); base[25] = base[24] + SIMD3(0, 0.13, 0)
        var positions: [Float] = [], frames: [PoseFrame] = [], detections: [BatDetection] = []
        for time in times {
            let body = base.map { $0 + SIMD3(time * 0.5, time * 0.08, 0) }
            for p in body { positions.append(contentsOf: [Float(p.x), Float(p.y), Float(p.z)]) }
            var points: [String: PosePoint] = [:]
            for (index, joint) in joints.enumerated() {
                let image = camera.project(body[joint])
                points[MotionContract.inputNames[index]] = PosePoint(x: image.x / 1.5, y: image.y, confidence: 0.95)
            }
            frames.append(PoseFrame(time: origin + time, points: points, people: 1))
            let knob = body[14] + camera.horizontal * 0.015
            let tip = knob + simd_normalize(SIMD3<Double>(0.8, 0.1, 0.6)) * 0.62
            let a = camera.project(tip), b = camera.project(knob)
            detections.append(BatDetection(time: origin + time, tip: BatPoint(x: a.x / 1.5, y: a.y, confidence: 0.95),
                                           knob: BatPoint(x: b.x / 1.5, y: b.y, confidence: 0.95), confidence: 0.95))
        }
        let pose = PoseResult(frames: frames, duration: 2, width: 1500, height: 1000, displayWidth: 1500, displayHeight: 1000,
                              nominalFPS: 60, measuredFPS: 60, selectedCaptureMode: "test")
        let motion = ReconstructedMotion(sourceTimeOrigin: origin, times: times, positions: positions, bases: [], embedding: [], battingSide: side,
                                         inferenceSeconds: 0, modelLoadSeconds: 0, preparationSeconds: 0)
        return (pose, motion, detections, times)
    }
}
