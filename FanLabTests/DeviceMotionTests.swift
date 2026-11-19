import XCTest
@testable import FanLab

final class DeviceMotionTests: XCTestCase {
    func testExistingCameraSceneThroughVisionAndCoreMLWithoutNewCapture() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires saved physical-camera scene and on-device Vision weights.")
        #else
        // This is the previously captured Nov 7 camera test scene, not a labeled
        // baseball swing. R is explicitly declared for this normalization test;
        // no batting side, motion accuracy or live-capture latency is inferred.
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let source = documents.appendingPathComponent("Swings/Swing-E98209F6-DE93-4557-9470-5CB844FB4AF0.source.mov")
        guard FileManager.default.fileExists(atPath: source.path) else { throw XCTSkip("Prior camera test scene is not present on this device.") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let clip = directory.appendingPathComponent("camera-scene.mov")
        let start = ContinuousClock.now
        try await ClipFinalizer.selectTwoSeconds(from: source, to: clip)
        let pose = try await PoseProcessor.analyze(url: clip, captureMode: "Saved physical camera test scene") { _ in }
        let input = try MotionInput.from(pose: pose, side: .right)
        let motion = try await HittingMotionEngine.shared.predict(input)
        let elapsed = HittingMotionEngine.seconds(since: start)
        XCTAssertEqual(pose.duration, 2, accuracy: 0.000001)
        XCTAssertEqual(pose.width, 3840); XCTAssertEqual(pose.height, 2160)
        XCTAssertEqual(pose.frames.count, 120)
        XCTAssertEqual(motion.positions.count, motion.times.count * 78)
        XCTAssertTrue(motion.positions.allSatisfy(\.isFinite))
        let report: [String: Any] = ["fixture":source.lastPathComponent,"declared_test_side":"R","accuracy_validated":false,
            "input_frames":pose.frames.count,"queries":motion.times.count,"duration":pose.duration,
            "observed_span":input.timestamps.last! - input.timestamps[0],
            "vision_seconds":pose.processingSeconds,"initial_model_load_seconds":motion.modelLoadSeconds,
            "input_preparation_seconds":motion.preparationSeconds,"prediction_seconds":motion.inferenceSeconds,
            "trim_vision_model_total_seconds":elapsed,"includes_live_capture_or_display":false]
        let data = try JSONSerialization.data(withJSONObject:report, options:[.prettyPrinted,.sortedKeys])
        let attachment = XCTAttachment(data:data,uniformTypeIdentifier:"public.json")
        attachment.name = "Physical saved-camera pipeline timing"; attachment.lifetime = .keepAlways; add(attachment)
        print("FanLab physical saved-camera pipeline: " + String(decoding:data,as:UTF8.self))
        #endif
    }
}
