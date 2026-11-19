import XCTest
import AVFoundation
import CoreImage
@testable import FanLab

final class CoreTests: XCTestCase {
    func testPhysicalGravityDistinguishesBothLandscapeDirectionsAndIgnoresFlatNoise() {
        XCTAssertEqual(CameraOrientationPolicy.resolveGravity(x: -1, y: 0, previous: nil), .landscapeLeft)
        XCTAssertEqual(CameraOrientationPolicy.resolveGravity(x: 1, y: 0, previous: nil), .landscapeRight)
        XCTAssertEqual(CameraOrientationPolicy.resolveGravity(x: 0, y: -1, previous: nil), .portrait)
        XCTAssertEqual(CameraOrientationPolicy.resolveGravity(x: 0, y: 1, previous: nil), .portraitUpsideDown)
        XCTAssertEqual(CameraOrientationPolicy.resolveGravity(x: 0.05, y: 0.05, previous: .landscapeLeft), .landscapeLeft)
        XCTAssertEqual(CameraOrientationPolicy.resolveGravity(x: 0.70, y: -0.70, previous: .portrait), .portrait)
        XCTAssertNil(CameraOrientationPolicy.resolveGravity(x: 0, y: 0, previous: nil))
    }
    func testPortraitInterfaceDoesNotTurnHorizontalCaptureIntoPortrait() throws {
        let left = try XCTUnwrap(CameraOrientationPolicy.snapshot(interface: .portrait, physical: .landscapeLeft, source: "test"))
        let right = try XCTUnwrap(CameraOrientationPolicy.snapshot(interface: .portrait, physical: .landscapeRight, source: "test"))
        XCTAssertEqual(left.rotationDegrees, 0)
        XCTAssertEqual(left.canvasRotationDegrees, 90)
        XCTAssertEqual(right.rotationDegrees, 180)
        XCTAssertEqual(right.canvasRotationDegrees, -90)
        XCTAssertEqual(CameraOrientationPolicy.snapshot(interface: .landscapeRight, physical: .landscapeLeft, source: "test")?.canvasRotationDegrees, 0)
        XCTAssertEqual(CameraOrientationPolicy.snapshot(interface: .landscapeLeft, physical: .landscapeRight, source: "test")?.canvasRotationDegrees, 0)
        XCTAssertNil(CameraOrientationPolicy.snapshot(interface: .unknown, physical: .landscapeLeft, source: "test"))
    }
    func testCanvasCompensatesAllPhysicalAndInterfaceCombinationsWithoutCropping() throws {
        let scenes: [(UIInterfaceOrientation, Double, CGSize)] = [
            (.portrait, 0, CGSize(width: 400, height: 800)),
            (.landscapeRight, 90, CGSize(width: 800, height: 400)),
            (.portraitUpsideDown, 180, CGSize(width: 400, height: 800)),
            (.landscapeLeft, -90, CGSize(width: 800, height: 400))]
        let positions: [(PhoneOrientation, Double)] = [(.portrait, 0), (.landscapeLeft, -90), (.portraitUpsideDown, 180), (.landscapeRight, 90)]
        for (scene, sceneAngle, bounds) in scenes {
            for (physical, deviceAngle) in positions {
                let delta = try XCTUnwrap(CameraOrientationPolicy.compensation(physical: physical, interface: scene))
                let finalAngle = (delta + sceneAngle + deviceAngle).truncatingRemainder(dividingBy: 360)
                XCTAssertEqual(finalAngle, 0, accuracy: 0.001, "Canvas must be upright in the physical world")
                let child = CameraOrientationPolicy.canvasSize(in: bounds, compensation: delta)
                let transformed = CGRect(origin: .zero, size: child).applying(CGAffineTransform(rotationAngle: delta * .pi / 180)).standardized
                XCTAssertEqual(transformed.width, bounds.width, accuracy: 0.001)
                XCTAssertEqual(transformed.height, bounds.height, accuracy: 0.001)
            }
        }
    }
    @MainActor
    func testAutoplayWaitsForReadinessUsesQuarterSpeedAndDoesNotRestartAfterPause() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await FixtureMovie.write(to: url, size: CGSize(width: 320, height: 180))
        let result = PoseResult(frames: [], duration: 2, width: 320, height: 180, displayWidth: 320, displayHeight: 180,
                                nominalFPS: 30, measuredFPS: 30, selectedCaptureMode: "test")
        let replay = ReplayModel(url: url, result: result)
        XCTAssertEqual(replay.player.rate, 0)
        replay.activate()
        for _ in 0..<100 {
            if replay.player.rate > 0 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(replay.player.currentItem?.status, .readyToPlay)
        XCTAssertEqual(replay.player.rate, 0.25)
        XCTAssertEqual(replay.speed, 0.25)
        replay.pause()
        replay.activate()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(replay.player.rate, 0, "A repeated appearance must not undo pause")
        replay.speed = 0.5
        replay.toggle()
        XCTAssertEqual(replay.player.rate, 0.5)
        replay.deactivate()
        replay.activate()
        XCTAssertEqual(replay.player.rate, 0, "Returning from background must not restart playback")
        replay.toggle()
        XCTAssertEqual(replay.player.rate, 0.5)
        replay.deactivate()
    }
    func testLargest4KAndFastestRateNotLowerResolutionHighSpeed() {
        let modes = [CapturePolicy.Format(index: 0, width: 1920, height: 1080, fps: 240),
                     .init(index: 1, width: 3840, height: 2160, fps: 30),
                     .init(index: 2, width: 3840, height: 2160, fps: 60),
                     .init(index: 3, width: 4032, height: 3024, fps: 30)]
        XCTAssertEqual(CapturePolicy.best(modes)?.index, 2)
        XCTAssertTrue(CapturePolicy.best(modes)!.is4K)
        XCTAssertEqual(CapturePolicy.best([modes[0]])?.index, 0)
        XCTAssertFalse(CapturePolicy.best([modes[0]])!.is4K)
        XCTAssertNil(CapturePolicy.best([]))
        XCTAssertEqual(CapturePolicy.best(modes + [.init(index: 4, width: 4096, height: 2160, fps: 30)])?.index, 4)
    }

    func testPTSLookupDoesNotInventOrHoldMissingPose() {
        let joint = PosePoint(x: 0.2, y: 0.3, confidence: 0.9)
        let result = PoseResult(frames: [.init(time: 0.1, points: ["nose": joint], people: 1),
                                        .init(time: 0.135, points: [:], people: 0),
                                        .init(time: 0.17, points: ["nose": joint], people: 1)],
                                duration: 2, width: 3840, height: 2160, displayWidth: 2160, displayHeight: 3840,
                                nominalFPS: 30, measuredFPS: 30, selectedCaptureMode: "test")
        XCTAssertNil(result.frame(at: 0.05))
        XCTAssertEqual(result.frame(at: 0.134)?.points.count, 1)
        XCTAssertEqual(result.frame(at: 0.14)?.points.count, 0)
        XCTAssertNil(result.frame(at: 0.9))
        XCTAssertNil(result.frame(at: .nan))
    }

    func testConfidenceAndLetterboxMapping() {
        let visible = PosePoint(x: 0.25, y: 0.75, confidence: 0.9)
        let uncertain = PosePoint(x: 0.3, y: 0.3, confidence: 0.2)
        XCTAssertEqual(Skeleton.map(visible, into: CGRect(x: 10, y: 100, width: 400, height: 200)), CGPoint(x: 110, y: 250))
        XCTAssertTrue(Skeleton.visibleBones(in: .init(time: 0, points: ["nose": visible, "neck": uncertain], people: 1)).isEmpty)
        XCTAssertEqual(Skeleton.visibleBones(in: .init(time: 0, points: ["nose": visible, "neck": visible], people: 1)).count, 1)
        XCTAssertFalse(PosePoint(x: .nan, y: 0, confidence: 1).visible)
        XCTAssertFalse(PosePoint(x: 2, y: 0, confidence: 1).visible)
    }

    func testOrientationAndMirrorCoordinateTransforms() {
        let size = CGSize(width: 960, height: 540)
        let transforms: [CGAffineTransform] = [
            .identity, .init(a: 0, b: 1, c: -1, d: 0, tx: 540, ty: 0),
            .init(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 960),
            .init(a: -1, b: 0, c: 0, d: -1, tx: 960, ty: 540),
            .init(a: -1, b: 0, c: 0, d: 1, tx: 960, ty: 0),
            .init(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        ]
        for transform in transforms {
            let bounds = CGRect(origin: .zero, size: size).applying(transform).standardized
            let ciTransform = PoseProcessor.uprightTransform(size: size, trackTransform: transform)
            for sourceTopLeft in [CGPoint(x: 0, y: 0), CGPoint(x: 170, y: 300), CGPoint(x: 960, y: 540)] {
                let expected = sourceTopLeft.applying(transform)
                let ci = CGPoint(x: sourceTopLeft.x, y: size.height - sourceTopLeft.y).applying(ciTransform)
                XCTAssertEqual(ci.x, expected.x - bounds.minX, accuracy: 0.001)
                XCTAssertEqual(bounds.height - ci.y, expected.y - bounds.minY, accuracy: 0.001)
            }
        }
    }

    func testSequentialVideoProcessingUsesSourcePTSAndNoFabricatedSkeleton() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: url.deletingPathExtension().appendingPathExtension("json")) }
        try await FixtureMovie.write(to: url, size: CGSize(width: 320, height: 180), transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 180, ty: 0))
        let result = try await PoseProcessor.analyze(url: url, captureMode: "fixture", estimator: { _ in ([:], 0) }, progress: { _ in })
        XCTAssertEqual(result.duration, CapturePolicy.duration, accuracy: 1 / 30.0)
        XCTAssertEqual(result.frames.count, 60)
        XCTAssertEqual(result.measuredFPS, 30, accuracy: 0.01)
        XCTAssertEqual(result.displayWidth, 180)
        XCTAssertEqual(result.displayHeight, 320)
        XCTAssertEqual(result.detectedFrames, 0)
        XCTAssertTrue(result.processingSeconds > 0)
        for (i, frame) in result.frames.enumerated() { XCTAssertEqual(frame.time, Double(i) / 30, accuracy: 0.0001) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let saved = try JSONDecoder().decode(PoseResult.self, from: Data(contentsOf: url.deletingPathExtension().appendingPathExtension("json")))
        XCTAssertEqual(saved.frames.count, result.frames.count)
    }

    func testLosslessTwoSecondSelectionKeepsResolutionAndOrientation() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: destination) }
        let transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 180, ty: 0)
        try await FixtureMovie.write(to: source, size: CGSize(width: 320, height: 180), transform: transform, duration: 2.2)
        try await ClipFinalizer.selectTwoSeconds(from: source, to: destination)
        let asset = AVURLAsset(url: destination)
        let duration = try await asset.load(.duration).seconds
        let track = try await asset.loadTracks(withMediaType: .video).first!
        let size = try await track.load(.naturalSize)
        let actualTransform = try await track.load(.preferredTransform)
        XCTAssertEqual(duration, 2, accuracy: 0.001)
        XCTAssertEqual(size, CGSize(width: 320, height: 180))
        XCTAssertEqual(actualTransform, transform)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testDecodedPixelsMatchPlayerOrientationIncludingMirroring() async throws {
        let transforms: [CGAffineTransform] = [
            .identity, .init(a: 0, b: 1, c: -1, d: 0, tx: 180, ty: 0),
            .init(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 320),
            .init(a: -1, b: 0, c: 0, d: -1, tx: 320, ty: 180),
            .init(a: -1, b: 0, c: 0, d: 1, tx: 320, ty: 0)
        ]
        for transform in transforms {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
            defer {
                try? FileManager.default.removeItem(at: url)
                try? FileManager.default.removeItem(at: url.deletingPathExtension().appendingPathExtension("json"))
            }
            try await FixtureMovie.write(to: url, size: CGSize(width: 320, height: 180), transform: transform)
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
            let expected = try await generator.image(at: .zero).image
            var actual: CGImage?
            _ = try await PoseProcessor.analyze(url: url, captureMode: "orientation fixture", estimator: { image in
                if actual == nil { actual = image }
                return ([:], 0)
            }, progress: { _ in })
            let actualImage = try XCTUnwrap(actual)
            XCTAssertEqual(actualImage.width, expected.width)
            XCTAssertEqual(actualImage.height, expected.height)
            let a = centroid(actualImage), e = centroid(expected)
            XCTAssertEqual(a.x, e.x, accuracy: 2, "Horizontal orientation must match AVFoundation")
            XCTAssertEqual(a.y, e.y, accuracy: 2, "Vertical orientation must match AVFoundation")
        }
    }
    private func centroid(_ image: CGImage) -> CGPoint {
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        var xTotal = 0.0, yTotal = 0.0, count = 0.0
        bytes.withUnsafeMutableBytes { memory in
            let context = CGContext(data: memory.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                    bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        for y in 0..<height { for x in 0..<width {
            let offset = (y * width + x) * 4
            if bytes[offset + 1] > 140 && bytes[offset + 2] > 100 {
                xTotal += Double(x); yTotal += Double(y); count += 1
            }
        } }
        XCTAssertGreaterThan(count, 100)
        return CGPoint(x: xTotal / max(count, 1), y: yTotal / max(count, 1))
    }
}
