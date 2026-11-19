import XCTest
@testable import FanLab

/// Conversion parity is an integration check, not a real-video accuracy claim.
final class HittingMotionTests: XCTestCase {
    private struct PreparationReference: Decodable {
        struct Case: Decodable {
            struct Expected: Decodable {
                let x: [[Float]]
                let time: [Float]
                let frame: [Float]
                let origin_image_height_units: [Double]
                let scale_image_height_units: Double
            }
            let name: String
            let input: MotionInput?
            let expected: Expected
        }
        struct Restoration: Decodable {
            let canonical_positions: [[Float]]
            let canonical_bases: [[[Float]]]
            let expected_positions: [[Float]]
            let expected_bases: [[[Float]]]
        }
        let cases: [Case]
        let left_restoration_sentinel: Restoration
    }

    private struct PythonOutput: Decodable {
        let time_seconds: [Double]
        let positions_body_units: [[[Float]]]
        let basis_coefficients: [[[[Float]]]]
        let embedding_512: [Float]
    }

    private struct SwiftOutput: Decodable {
        let positions: [Float]
        let bases: [Float]
        let embedding: [Float]
    }

    private struct OutputSchema: Decodable {
        struct Output: Decodable { let opposite_indices: [Int] }
        let output: Output
    }

    private func resourceData(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "json")
                                ?? Bundle.main.url(forResource: name, withExtension: "json"),
                                "Missing test resource: \(name).json")
        return try Data(contentsOf: url)
    }

    private func decode<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
        try JSONDecoder().decode(type, from: resourceData(name))
    }

    private func fixture() throws -> MotionInput {
        try decode(MotionInput.self, "example-input")
    }

    private func scaler() throws -> MotionScaler {
        try decode(MotionScaler.self, "scaler")
    }

    private func assertClose(_ actual: [Float], _ expected: [Float], tolerance: Float,
                             _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.count, expected.count, message, file: file, line: line)
        guard actual.count == expected.count else { return }
        XCTAssertTrue(actual.allSatisfy(\.isFinite), "Nonfinite output. \(message)", file: file, line: line)
        let maxError = zip(actual, expected).reduce(Float(0)) { max($0, abs($1.0 - $1.1)) }
        XCTAssertLessThanOrEqual(maxError, tolerance, "Maximum absolute error. \(message)", file: file, line: line)
    }

    func testPreparationMatchesIndependentPythonForBothSidesAndMissingSupport() throws {
        let reference = try decode(PreparationReference.self, "model-preparation-reference")
        let scaler = try scaler()
        for item in reference.cases {
            let input: MotionInput
            if let embedded = item.input {
                input = embedded
            } else {
                input = try decode(MotionInput.self, (item.name as NSString).deletingPathExtension)
            }
            let prepared = try MotionPreparation.prepare(input, scaler: scaler)
            assertClose(prepared.x, item.expected.x.flatMap { $0 }, tolerance: 0.000002, item.name)
            XCTAssertEqual(prepared.time, item.expected.time, item.name)
            XCTAssertEqual(prepared.frame, item.expected.frame, item.name)
            XCTAssertEqual(prepared.origin.count, 2)
            for coordinate in 0..<min(2, prepared.origin.count) {
                XCTAssertEqual(prepared.origin[coordinate], item.expected.origin_image_height_units[coordinate],
                               accuracy: 1e-12, item.name)
            }
            XCTAssertEqual(prepared.scale, item.expected.scale_image_height_units, accuracy: 1e-12, item.name)
        }
    }

    func testMissingJointsStayZeroButEveryObservedFrameKeepsItsClockAndMask() throws {
        var input = try fixture()
        // A whole missed detection is still a real captured frame; do not erase its time.
        input.valid[10] = Array(repeating: false, count: 12)
        // Treat a nonfinite detector wrist as unavailable despite its claimed validity.
        input.xy[11][4] = [Double.nan, 0.5]
        let prepared = try MotionPreparation.prepare(input, scaler: scaler())
        XCTAssertEqual(prepared.frame, Array(repeating: 1, count: input.timestamps.count))
        XCTAssertEqual(Array(prepared.x[(10 * 36)..<(11 * 36)]), Array(repeating: 0, count: 36))
        XCTAssertEqual(prepared.time[10], Float(input.timestamps[10] - input.timestamps[0]))
        for frame in 30..<36 {
            // Supplied fixture contains [null,null] for the unavailable right wrist.
            XCTAssertEqual(prepared.x[frame * 36 + 10], 0)
            XCTAssertEqual(prepared.x[frame * 36 + 11], 0)
            XCTAssertEqual(prepared.x[frame * 36 + 29], 0)
        }
        XCTAssertEqual(prepared.x[11 * 36 + 8], 0)
        XCTAssertEqual(prepared.x[11 * 36 + 9], 0)
        XCTAssertEqual(prepared.x[11 * 36 + 28], 0)
    }

    func testRejectsMissingNormalizationSupportAndDegenerateBodies() throws {
        var missing = try fixture()
        for frame in missing.valid.indices { missing.valid[frame][10] = false }
        XCTAssertThrowsError(try MotionPreparation.prepare(missing, scaler: scaler()))
        var degenerate = try fixture()
        degenerate.xy = Array(repeating: Array(repeating: [0.5, 0.5], count: 12), count: degenerate.xy.count)
        XCTAssertThrowsError(try MotionPreparation.prepare(degenerate, scaler: scaler()))
        var outside = try fixture()
        outside.xy[0][4][0] = 1.01
        XCTAssertThrowsError(try MotionPreparation.prepare(outside, scaler: scaler()))
    }

    func testShapeAndClockValidationRejectsTruncationAndTimeStretching() throws {
        let original = try fixture()
        let scaler = try scaler()
        var input = original
        input.xy = Array(original.xy.prefix(1)); input.valid = Array(original.valid.prefix(1))
        input.timestamps = Array(original.timestamps.prefix(1))
        XCTAssertThrowsError(try MotionPreparation.prepare(input, scaler: scaler))
        input = original
        input.xy = Array(repeating: original.xy[0], count: 2305)
        input.valid = Array(repeating: original.valid[0], count: 2305)
        input.timestamps = (0..<2305).map { Double($0) / 60 }
        XCTAssertThrowsError(try MotionPreparation.prepare(input, scaler: scaler))
        input = original; input.queryElapsed = []
        XCTAssertThrowsError(try MotionPreparation.prepare(input, scaler: scaler))
        input.queryElapsed = (0..<2305).map { Double($0) / 2305 }
        XCTAssertThrowsError(try MotionPreparation.prepare(input, scaler: scaler))
        input = original; input.timestamps[1] = input.timestamps[0]
        XCTAssertThrowsError(try MotionPreparation.prepare(input, scaler: scaler))
        input = original; input.timestamps[1] = .nan
        XCTAssertThrowsError(try MotionPreparation.prepare(input, scaler: scaler))
        input = original; input.timestamps[2] = input.timestamps[1] + 1e-10
        XCTAssertThrowsError(try MotionPreparation.prepare(input, scaler: scaler),
                             "Times that collapse together in float32 are not usable by Core ML")
        input = original; input.queryElapsed = [0.1, 0.1 + 1e-10]
        XCTAssertThrowsError(try MotionPreparation.prepare(input, scaler: scaler))
        input = original; input.width = 0
        XCTAssertThrowsError(try MotionPreparation.prepare(input, scaler: scaler))
        input = original; input.height = .infinity
        XCTAssertThrowsError(try MotionPreparation.prepare(input, scaler: scaler))
        input = original
        input.xy = Array(input.xy.prefix(2)); input.valid = Array(input.valid.prefix(2))
        input.timestamps = Array(input.timestamps.prefix(2)); input.queryElapsed = [0]
        let minimal = try MotionPreparation.prepare(input, scaler: scaler)
        XCTAssertEqual(minimal.time.count, 2)
        XCTAssertEqual(minimal.query, [0])
    }

    func testQueryEndpointRoundoffIsClampedButExtrapolationIsRejected() throws {
        var input = try fixture()
        let scaler = try scaler()
        let support = try XCTUnwrap(input.timestamps.last) - input.timestamps[0]
        input.queryElapsed = [0, support + 0.0000005]
        let prepared = try MotionPreparation.prepare(input, scaler: scaler)
        XCTAssertEqual(prepared.query.last, Float(support))
        XCTAssertEqual(prepared.time.last, Float(support))
        input.queryElapsed = [0, support + 0.000002]
        XCTAssertThrowsError(try MotionPreparation.prepare(input, scaler: scaler))
        input.queryElapsed = [-0.000002, support]
        XCTAssertThrowsError(try MotionPreparation.prepare(input, scaler: scaler))
        input.queryElapsed = [support, 0]
        XCTAssertThrowsError(try MotionPreparation.prepare(input, scaler: scaler))
        input.queryElapsed = [.nan]
        XCTAssertThrowsError(try MotionPreparation.prepare(input, scaler: scaler))
    }

    func testOriginalSideRestorationUsesAllAsymmetricJointIndicesAndBothBasisMirrors() throws {
        let reference = try decode(PreparationReference.self, "model-preparation-reference").left_restoration_sentinel
        let canonicalPositions = reference.canonical_positions.flatMap { $0 }
        let canonicalBases = reference.canonical_bases.flatMap { $0.flatMap { $0 } }
        let left = try decode(MotionInput.self, "example-left").side
        let right = try fixture().side
        let restored = MotionContract.restore(positions: canonicalPositions, bases: canonicalBases, side: left)
        XCTAssertEqual(restored.positions, reference.expected_positions.flatMap { $0 })
        XCTAssertEqual(restored.bases, reference.expected_bases.flatMap { $0.flatMap { $0 } })
        let twice = MotionContract.restore(positions: restored.positions, bases: restored.bases, side: left)
        XCTAssertEqual(twice.positions, canonicalPositions)
        XCTAssertEqual(twice.bases, canonicalBases)
        let untouched = MotionContract.restore(positions: canonicalPositions, bases: canonicalBases, side: right)
        XCTAssertEqual(untouched.positions, canonicalPositions)
        XCTAssertEqual(untouched.bases, canonicalBases)
    }

    func testPoseAdapterUsesNamedVisionJointsOrientedAspectAndObservedSupport() throws {
        let input = try fixture()
        let source = input.fixturePose()
        let frames = source.frames.enumerated().map { index, frame in
            PoseFrame(time: 20 + Double(index) / 60, points: frame.points, people: frame.people)
        }
        // Natural encoded size differs from the upright image's coordinate space.
        let pose = PoseResult(frames: frames, duration: 2.25, width: 3840, height: 2160,
                              displayWidth: 2160, displayHeight: 3840, nominalFPS: 60, measuredFPS: 60,
                              selectedCaptureMode: "test")
        let preparedInput = try MotionInput.from(pose: pose, side: .left)
        XCTAssertEqual(preparedInput.side, .left)
        XCTAssertEqual(preparedInput.width, 2160)
        XCTAssertEqual(preparedInput.height, 3840)
        XCTAssertEqual(preparedInput.timestamps, frames.map(\.time))
        XCTAssertEqual(preparedInput.xy[0], input.xy[0])
        XCTAssertEqual(preparedInput.valid[30][5], false)
        XCTAssertEqual(preparedInput.queryElapsed.first, 0)
        XCTAssertEqual(try XCTUnwrap(preparedInput.queryElapsed.last), 2, accuracy: 1e-12,
                       "The queries end at last observed PTS, not asset duration")
        XCTAssertLessThan(try XCTUnwrap(preparedInput.queryElapsed.last), pose.duration)
        var ambiguousFrames = frames
        ambiguousFrames[30] = PoseFrame(time: frames[30].time, points: [:], people: 2)
        let ambiguous = PoseResult(frames: ambiguousFrames, duration: 2, width: 3840, height: 2160,
                                   displayWidth: 3840, displayHeight: 2160, nominalFPS: 60, measuredFPS: 60,
                                   selectedCaptureMode: "test")
        XCTAssertThrowsError(try MotionInput.from(pose: ambiguous, side: .right),
                             "An ambiguous frame cannot silently merge people into one swing")
    }

    func testCoreMLRightFixtureMatchesSuppliedPythonOutput() async throws {
        let input = try fixture()
        let expected = try decode(PythonOutput.self, "example-expected")
        let result = try await HittingMotionEngine.shared.predict(input)
        // The package's CPU and CPU+GPU parity reports use a 0.001 max-absolute tolerance.
        assertClose(result.positions, expected.positions_body_units.flatMap { $0.flatMap { $0 } },
                    tolerance: 0.001, "R positions vs supplied Python output")
        assertClose(result.bases, expected.basis_coefficients.flatMap { $0.flatMap { $0.flatMap { $0 } } },
                    tolerance: 0.001, "R raw bases vs supplied Python output")
        assertClose(result.embedding, expected.embedding_512, tolerance: 0.001, "R embedding")
        XCTAssertEqual(result.times.count, expected.time_seconds.count)
        for (actual, expected) in zip(result.times, expected.time_seconds) {
            XCTAssertEqual(actual, expected, accuracy: 1e-6)
        }
        XCTAssertEqual(result.battingSide, .right)
        XCTAssertGreaterThan(result.inferenceSeconds, 0)
        XCTAssertGreaterThan(result.modelLoadSeconds, 0)
        print("FanLab CoreML R parity: samples=\(input.timestamps.count), queries=\(result.times.count), load=\(result.modelLoadSeconds)s, prepare=\(result.preparationSeconds)s, predict=\(result.inferenceSeconds)s")
    }

    func testCoreMLLeftFixtureMatchesSuppliedCanonicalOutputAndIndependentRestoration() async throws {
        let input = try decode(MotionInput.self, "example-left")
        let canonical = try decode(SwiftOutput.self, "swift-left-output")
        let opposite = try decode(OutputSchema.self, "schema").output.opposite_indices
        XCTAssertEqual(opposite.count, 26)
        guard opposite.count == 26 else { return }
        // The packaged L output is canonical; restore it here without calling production restore.
        var expectedPositions: [Float] = [], expectedBases: [Float] = []
        for frame in input.queryElapsed.indices {
            for joint in opposite {
                expectedPositions += [-canonical.positions[frame * 78 + joint * 3],
                                      canonical.positions[frame * 78 + joint * 3 + 1],
                                      canonical.positions[frame * 78 + joint * 3 + 2]]
                let offset = frame * 234 + joint * 9
                let signs: [Float] = [1, -1, -1, -1, 1, 1, -1, 1, 1]
                expectedBases += (0..<9).map { canonical.bases[offset + $0] * signs[$0] }
            }
        }
        let result = try await HittingMotionEngine.shared.predict(input)
        assertClose(result.positions, expectedPositions, tolerance: 0.001, "L original-side positions")
        assertClose(result.bases, expectedBases, tolerance: 0.001, "L original-side raw bases")
        assertClose(result.embedding, canonical.embedding, tolerance: 0.001, "L embedding remains canonical")
        XCTAssertEqual(result.battingSide, .left)
        print("FanLab CoreML L parity: samples=\(input.timestamps.count), queries=\(result.times.count), prepare=\(result.preparationSeconds)s, predict=\(result.inferenceSeconds)s")
    }

    func testCoreMLLongFlexibleFixtureAgreesWithIndependentQuerySubset() async throws {
        var input = try decode(MotionInput.self, "example-long")
        let full = try await HittingMotionEngine.shared.predict(input)
        XCTAssertEqual(input.timestamps.count, 576)
        XCTAssertEqual(full.times.count, 2301)
        XCTAssertEqual(full.positions.count, 2301 * 78)
        let selected = [0, full.times.count / 2, full.times.count - 1]
        input.queryElapsed = selected.map { full.times[$0] }
        let subset = try await HittingMotionEngine.shared.predict(input)
        let expectedPositions = selected.flatMap { Array(full.positions[($0 * 78)..<(($0 + 1) * 78)]) }
        let expectedBases = selected.flatMap { Array(full.bases[($0 * 234)..<(($0 + 1) * 234)]) }
        assertClose(subset.positions, expectedPositions, tolerance: 0.001,
                    "Decoder queries must preserve real time when Q changes")
        assertClose(subset.bases, expectedBases, tolerance: 0.001)
        assertClose(subset.embedding, full.embedding, tolerance: 0.001,
                    "Whole-swing embedding must be independent of decoder query count")
        print("FanLab CoreML long fixture: samples=576, queries=2301, predict=\(full.inferenceSeconds)s")
    }

    private actor PredictionGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var opened = false
        var waiting: Bool { continuation != nil }
        func wait() async {
            if opened { return }
            await withCheckedContinuation { continuation = $0 }
        }
        func open() {
            opened = true
            continuation?.resume()
            continuation = nil
        }
    }

    func testCancelledRequestCannotReturnAStaleReconstruction() async throws {
        let input = try fixture()
        let gate = PredictionGate()
        let job = Task {
            await gate.wait()
            return try await HittingMotionEngine.shared.predict(input)
        }
        for _ in 0..<200 {
            if await gate.waiting { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let waiting = await gate.waiting
        XCTAssertTrue(waiting, "The request should reach the deterministic cancellation gate")
        job.cancel()
        await gate.open()
        do {
            _ = try await job.value
            XCTFail("Cancelled reconstruction returned a result")
        } catch is CancellationError {
            // Expected: a stale request cannot deliver a new result to the session.
        } catch {
            XCTFail("Expected cancellation, received \(error)")
        }
    }
}
