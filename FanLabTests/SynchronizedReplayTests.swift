import XCTest
import AVFoundation
import UIKit
import simd
@testable import FanLab

@MainActor
final class SynchronizedReplayTests: XCTestCase {
    private struct Marker {
        let pts: Double
        let rgb: SIMD3<Double>
    }
    // Deliberately uneven frame durations. Pixel identity is an independent
    // reference for the timestamp; requested seek position is not the oracle.
    private let markers: [Marker] = [
        .init(pts: 0, rgb: SIMD3(1, 0, 0)),
        .init(pts: 0.13, rgb: SIMD3(0, 1, 0)),
        .init(pts: 0.37, rgb: SIMD3(0, 0, 1)),
        .init(pts: 0.71, rgb: SIMD3(1, 1, 0)),
        .init(pts: 1.10, rgb: SIMD3(0, 1, 1)),
        .init(pts: 1.69, rgb: SIMD3(1, 0, 1)),
        .init(pts: 1.99, rgb: SIMD3(1, 1, 1))
    ]

    private func motion() -> ReconstructedMotion {
        let times = [0.0, 0.1, 0.5, 0.8, 1.2, 1.6, 1.86]
        var positions: [Float] = []
        for time in times {
            for joint in 0..<26 {
                // Analytic trajectory at independent query times, not video indices.
                positions += [Float(Double(joint) * 0.01 + 2 * time), Float(-3 * time), Float(1 + time * 0.5)]
            }
        }
        return ReconstructedMotion(sourceTimeOrigin: 0.13, times: times, positions: positions,
                                   bases: Array(repeating: 0, count: times.count * 234),
                                   embedding: Array(repeating: 0, count: 512), battingSide: .right,
                                   inferenceSeconds: 0, modelLoadSeconds: 0, preparationSeconds: 0)
    }

    private func makeVideo(sampleTimes: [CMTime]? = nil) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sync-markers-\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let width = 160, height = 96
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: false]
        ])
        input.expectsMediaDataInRealTime = false
        if let timeScale = sampleTimes?.first?.timescale { input.mediaTimeScale = timeScale }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? failure("Fixture encoder could not start") }
        writer.startSession(atSourceTime: .zero)
        for (index, marker) in markers.enumerated() {
            let deadline = Date().addingTimeInterval(5)
            while !input.isReadyForMoreMediaData && Date() < deadline {
                if let error = writer.error { throw error }
                try await Task.sleep(for: .milliseconds(2))
            }
            guard input.isReadyForMoreMediaData else { throw failure("Fixture encoder timed out") }
            var buffer: CVPixelBuffer?
            let pool = try XCTUnwrap(adaptor.pixelBufferPool)
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            let context = try XCTUnwrap(CGContext(data: CVPixelBufferGetBaseAddress(pixels), width: width, height: height,
                                                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixels),
                                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmapInfo))
            context.setFillColor(red: CGFloat(marker.rgb.x), green: CGFloat(marker.rgb.y), blue: CGFloat(marker.rgb.z), alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            let pts = sampleTimes?[index] ?? CMTime(seconds: marker.pts, preferredTimescale: 1000)
            guard adaptor.append(pixels, withPresentationTime: pts) else {
                throw writer.error ?? failure("Could not write marker")
            }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: 2, preferredTimescale: 1000))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? failure("Fixture encoder failed") }
        return url
    }

    private func overlayPose() -> PoseResult {
        var pose = PoseResult(frames: markers.map { marker in
            PoseFrame(time: marker.pts, points: ["nose": PosePoint(x: marker.pts / 2, y: 0.25, confidence: 0.9)], people: 1)
        }, duration: 2, width: 160, height: 96, displayWidth: 160, displayHeight: 96,
            nominalFPS: 60, measuredFPS: 60, selectedCaptureMode: "Independent marker observations")
        pose.batDetections = markers.map { BatDetection(time: $0.pts,
            tip: BatPoint(x: 0.8, y: 0.2, confidence: 0.9), knob: BatPoint(x: 0.5, y: 0.4, confidence: 0.9), confidence: 0.8) }
        return pose
    }

    private func failure(_ message: String) -> NSError {
        NSError(domain: "FanLab.SyncTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func waitFor(_ replay: SynchronizedReplayModel, timeout: TimeInterval = 6,
                         _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            replay.refreshFrame()
            if condition() { return }
            if let error = replay.error { throw failure(error) }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw failure("Timed out: video=\(replay.time), seeking=\(replay.seeking), rate=\(replay.player.rate), \(replay.diagnosticState)")
    }

    func testRecordedH264WithBFramesStartsAndSeeks() async throws {
        guard let url = Bundle(for: Self.self).url(forResource: "recorded-replay-bframes", withExtension: "mov") else {
            throw XCTSkip("Optional private recorded-video fixture is not included in the public repository.")
        }
        let replay = SynchronizedReplayModel(url: url, motion: motion(), duration: 2, schedulesDisplayLink: false)
        replay.activate(); replay.sceneReady()
        defer { replay.deactivate() }
        try await waitFor(replay) { replay.frame != nil && replay.actualRate == 0.25 }
        replay.pause()
        let cases: [(Double, Double)] = [(0, 0), (1.0 / 60 - 1e-8, 0), (1.0 / 60, 1.0 / 60),
            (0.57, 34.0 / 60), (0.57, 34.0 / 60), (0.55, 33.0 / 60),
            (1, 1), (1.9, 114.0 / 60), (2, 119.0 / 60), (0, 0)]
        for (requested, expected) in cases {
            replay.seek(requested)
            try await waitFor(replay) { !replay.seeking }
            XCTAssertNil(replay.error, replay.diagnosticState)
            let frame = try XCTUnwrap(replay.frame)
            XCTAssertEqual(frame.sourcePTS, expected, accuracy: 0.001)
            XCTAssertEqual(frame.motionTime, max(0, expected - 0.13), accuracy: 0.001)
            XCTAssertGreaterThan(frame.image.width, 500)
        }
        replay.seek(1.8); replay.seek(0.57)
        try await waitFor(replay) { !replay.seeking }
        XCTAssertEqual(try XCTUnwrap(replay.frame).sourcePTS, 34.0 / 60, accuracy: 0.001)
    }

    func testUnavailableIndexedFrameEndsSeekAndAllowsRecovery() async throws {
        guard let url = Bundle(for: Self.self).url(forResource: "recorded-replay-bframes", withExtension: "mov") else {
            throw XCTSkip("Optional private recorded-video fixture is not included in the public repository.")
        }
        let replay = SynchronizedReplayModel(url: url, motion: motion(), duration: 2,
                                            sourceSampleTimes: [2.0 / 60, 1, 119.0 / 60], schedulesDisplayLink: false)
        replay.activate(); replay.sceneReady()
        defer { replay.deactivate() }
        try await waitFor(replay) { replay.error != nil }
        XCTAssertFalse(replay.seeking); XCTAssertFalse(replay.playing)
        replay.seek(1)
        try await waitFor(replay) { !replay.seeking && replay.frame != nil }
        XCTAssertNil(replay.error)
        XCTAssertEqual(try XCTUnwrap(replay.frame).sourcePTS, 1, accuracy: 0.001)
    }

    func testRational5994FrameBoundariesPreserveActualPixelAndPTS() async throws {
        let times = (0..<markers.count).map { CMTime(value: Int64($0 * 1001), timescale: 60000) }
        let url = try await makeVideo(sampleTimes: times)
        defer { try? FileManager.default.removeItem(at: url) }
        let replay = SynchronizedReplayModel(url: url, motion: motion(), duration: 2, schedulesDisplayLink: false)
        replay.activate(); replay.sceneReady(); replay.pause()
        defer { replay.deactivate() }
        try await waitFor(replay) { replay.frame != nil }
        for index in times.indices {
            replay.seek(times[index].seconds)
            try await waitFor(replay) { !replay.seeking }
            XCTAssertNil(replay.error, replay.diagnosticState)
            let frame = try XCTUnwrap(replay.frame)
            XCTAssertEqual(frame.sourcePTS, times[index].seconds, accuracy: 1e-8)
            XCTAssertEqual(try pixelMarker(frame.image).pts, markers[index].pts, accuracy: 1e-8)
        }
    }

    private func pixelMarker(_ image: CGImage) throws -> Marker {
        var rgba = [UInt8](repeating: 0, count: 4)
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        try rgba.withUnsafeMutableBytes { memory in
            let context = try XCTUnwrap(CGContext(data: memory.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                                bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmapInfo))
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        let actual = SIMD3(Double(rgba[0]), Double(rgba[1]), Double(rgba[2])) / 255
        let ordered = markers.sorted { simd_distance($0.rgb, actual) < simd_distance($1.rgb, actual) }
        let marker = try XCTUnwrap(ordered.first)
        let nearest = simd_distance(marker.rgb, actual)
        let runnerUp = simd_distance(ordered[1].rgb, actual)
        // H.264/YCbCr and Core Image color conversion can shift RGB magnitudes.
        // The winning code color must still be close and decisively separated.
        XCTAssertLessThan(nearest, 0.4,
                          "Decoded fixture color is too far from a marker: RGBA=\(rgba), nearest=\(nearest)")
        XCTAssertGreaterThan(runnerUp - nearest, 0.3,
                             "Decoded fixture identity is ambiguous: RGBA=\(rgba), nearest=\(nearest), runnerUp=\(runnerUp)")
        return marker
    }

    private func assertAlignment(_ replay: SynchronizedReplayModel, motion: ReconstructedMotion,
                                 surface: ReplayComparisonSurface? = nil,
                                 file: StaticString = #filePath, line: UInt = #line) throws {
        let frame = try XCTUnwrap(replay.frame, file: file, line: line)
        let marker = try pixelMarker(frame.image)
        // This PTS comes from the encoded frame's color, not from the player clock.
        XCTAssertEqual(frame.sourcePTS, marker.pts, accuracy: 0.002, file: file, line: line)
        let expectedTime = min(1.86, max(0, marker.pts - 0.13))
        XCTAssertEqual(frame.motionTime, expectedTime, accuracy: 0.002, file: file, line: line)
        let point = try XCTUnwrap(MotionSkeleton.points(at: frame.motionTime, times: motion.times,
                                                       positions: motion.positions).first, file: file, line: line)
        XCTAssertEqual(point.x, Float(expectedTime * 2), accuracy: 0.004, file: file, line: line)
        XCTAssertEqual(point.y, Float(1 + expectedTime * 0.5), accuracy: 0.004, file: file, line: line)
        XCTAssertEqual(point.z, Float(expectedTime * 3), accuracy: 0.006, file: file, line: line)
        if let surface {
            // Inspect the actual submitted image and scene time, not only the
            // model state that a view might accidentally fail to consume.
            let video = try XCTUnwrap(surface.subviews.first { $0.accessibilityIdentifier == "replayVideo" },
                                      file: file, line: line)
            let contents = try XCTUnwrap(video.layer.sublayers?.first?.contents, file: file, line: line)
            XCTAssertEqual(CFGetTypeID(contents as CFTypeRef), CGImage.typeID, file: file, line: line)
            let image = contents as! CGImage
            XCTAssertEqual(try pixelMarker(image).pts, marker.pts, accuracy: 0.002, file: file, line: line)
            XCTAssertEqual(surface.motionSurface.displayedTime, expectedTime, accuracy: 0.002, file: file, line: line)
            XCTAssertEqual(try XCTUnwrap(surface.detectionOverlay.displayedSourcePTS), marker.pts, accuracy: 0.002)
            XCTAssertEqual(try XCTUnwrap(surface.detectionOverlay.displayedBodyPTS), marker.pts, accuracy: 0.002)
            XCTAssertEqual(try XCTUnwrap(surface.detectionOverlay.displayedBatPTS), marker.pts, accuracy: 0.002)
        }
    }

    func testDisplayedVideoPixelsDriveMotionAtNonuniformPTSAndNonzeroOrigin() async throws {
        let url = try await makeVideo()
        defer { try? FileManager.default.removeItem(at: url) }
        let reconstructed = motion()
        let replay = SynchronizedReplayModel(url: url, motion: reconstructed, duration: 2, schedulesDisplayLink: false)
        defer { replay.deactivate() }
        let surface = ReplayComparisonSurface(motion: reconstructed, replay: replay, fixture: false, pose: overlayPose())
        surface.frame = CGRect(x: 0, y: 0, width: 800, height: 400)
        surface.layoutIfNeeded()
        surface.configure(style: .joints, reset: 0)
        defer { surface.detach() }
        replay.activate(); replay.pause(); replay.sceneReady()
        try await waitFor(replay) { replay.player.currentItem?.status == .readyToPlay && replay.frame != nil }
        for requested in [0.0, 0.20, 0.55, 0.82, 1.40, 1.80] {
            replay.seek(requested)
            try await waitFor(replay) { !replay.seeking }
            try assertAlignment(replay, motion: reconstructed, surface: surface)
            XCTAssertFalse(replay.playing)
            XCTAssertEqual(replay.player.rate, 0)
            XCTAssertEqual(replay.player.currentTime().seconds, requested, accuracy: 0.002,
                           "The video clock must retain the requested time within the held frame; resume must not rewind to the frame's PTS")
            if requested == 0.55 {
                let frame = try XCTUnwrap(replay.frame)
                XCTAssertEqual(try pixelMarker(frame.image).pts, 0.37, accuracy: 0.002)
                XCTAssertGreaterThan(abs(frame.motionTime - (requested - 0.13)), 0.10,
                                     "Using requested seek time instead of displayed-frame time must fail")
            }
        }
        replay.seek(2)
        try await waitFor(replay) { !replay.seeking }
        try assertAlignment(replay, motion: reconstructed, surface: surface)
        let finalFrame = try XCTUnwrap(replay.frame)
        XCTAssertEqual(try pixelMarker(finalFrame.image).pts, 1.99, accuracy: 0.002)
        XCTAssertEqual(finalFrame.motionTime, 1.86, accuracy: 0.002)
        XCTAssertEqual(replay.time, 2, accuracy: 0.002, "The slider retains the full two-second asset timeline")
    }

    func testAutoplayRateChangesAndLatestSeekRespectPauseAndBackground() async throws {
        let url = try await makeVideo()
        defer { try? FileManager.default.removeItem(at: url) }
        let reconstructed = motion()
        let replay = SynchronizedReplayModel(url: url, motion: reconstructed, duration: 2, schedulesDisplayLink: false)
        defer { replay.deactivate() }
        replay.activate()
        XCTAssertFalse(replay.playing, "A visible scene is required before autoplay")
        replay.sceneReady()
        try await waitFor(replay) { replay.player.rate == 0.25 && replay.frame != nil }
        XCTAssertEqual(replay.speed, 0.25)
        replay.changeSpeed(0.5)
        try await waitFor(replay) { replay.player.rate == 0.5 }
        replay.seek(1.80)
        replay.seek(0.55)
        replay.pause()
        try await waitFor(replay) { !replay.seeking }
        XCTAssertEqual(try pixelMarker(XCTUnwrap(replay.frame).image).pts, 0.37, accuracy: 0.002,
                       "The older seek cannot overwrite the newer request")
        try assertAlignment(replay, motion: reconstructed)
        XCTAssertEqual(replay.player.rate, 0)
        replay.toggle()
        var earliestAfterResume = replay.player.currentTime().seconds
        try await waitFor(replay) {
            let clock = replay.player.currentTime().seconds
            earliestAfterResume = min(earliestAfterResume, clock)
            return clock > 0.57
        }
        XCTAssertGreaterThanOrEqual(earliestAfterResume, 0.548,
                                    "Resuming within a held VFR frame must not rewind to that frame's start")
        try assertAlignment(replay, motion: reconstructed)
        replay.pause()
        replay.deactivate(); replay.activate(); replay.sceneReady()
        try await Task.sleep(for: .milliseconds(150))
        replay.refreshFrame()
        XCTAssertFalse(replay.playing)
        XCTAssertEqual(replay.player.rate, 0, "Foreground and repeated readiness must preserve manual pause")
        XCTAssertEqual(replay.speed, 0.5)
        replay.seek(2)
        try await waitFor(replay) { !replay.seeking }
        replay.toggle() // Starts a return-to-start seek before playing.
        replay.pause()  // Must win even if the seek completes later.
        try await waitFor(replay) { !replay.seeking }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(replay.playing)
        XCTAssertEqual(replay.player.rate, 0, "A stale restart completion must not undo pause")
    }

    func testFullAssetEndsOnceWhileFinalInferredPoseIsHeld() async throws {
        let url = try await makeVideo()
        defer { try? FileManager.default.removeItem(at: url) }
        let reconstructed = motion()
        let replay = SynchronizedReplayModel(url: url, motion: reconstructed, duration: 2, schedulesDisplayLink: false)
        defer { replay.deactivate() }
        replay.activate(); replay.pause(); replay.sceneReady()
        try await waitFor(replay) { replay.player.currentItem?.status == .readyToPlay && replay.frame != nil }
        replay.seek(1.80)
        try await waitFor(replay) { !replay.seeking }
        replay.changeSpeed(1)
        replay.toggle()
        try await waitFor(replay) { !replay.playing && !replay.seeking && replay.time >= 1.999 }
        try assertAlignment(replay, motion: reconstructed)
        XCTAssertEqual(try XCTUnwrap(replay.frame).sourcePTS, 1.99, accuracy: 0.002)
        XCTAssertEqual(try XCTUnwrap(replay.frame).motionTime, 1.86, accuracy: 0.002)
        XCTAssertEqual(replay.player.rate, 0)
        replay.sceneReady(); replay.activate()
        try await Task.sleep(for: .milliseconds(120))
        replay.refreshFrame()
        XCTAssertEqual(replay.time, 2, accuracy: 0.002)
        XCTAssertFalse(replay.playing, "Reaching the end must not silently loop")
    }
}
