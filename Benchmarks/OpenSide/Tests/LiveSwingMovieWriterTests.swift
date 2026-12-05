import AVFoundation
import Foundation
import CoreImage

// The standalone and UI-test targets compile the writer without the inference pipeline.
struct BenchmarkFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private func checkMovie(from ticks: [Int], landscape: CaptureLandscape = .topLeft) async throws {
    let settings: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:],
                                    kCVPixelBufferBytesPerRowAlignmentKey: 2048]
    var slot: CVPixelBuffer?
    guard CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                              settings as CFDictionary, &slot) == kCVReturnSuccess, let slot else {
        throw BenchmarkFailure("Cannot create test camera buffer")
    }
    // A camera format description can include properties of its original surface.
    // The private copy has its own row stride and must not require those same properties.
    CVBufferSetAttachment(slot, kCVImageBufferColorPrimariesKey,
                          kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldNotPropagate)
    var format: CMVideoFormatDescription?
    guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: slot,
               formatDescriptionOut: &format) == noErr, let format else {
        throw BenchmarkFailure("Cannot create test camera format")
    }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("writer-test-\(UUID()).mov")
    defer { try? FileManager.default.removeItem(at: url) }
    let writer = try LiveSwingMovieWriter(url: url, format: format, landscape: landscape)
    let period = CMTime(value: 1, timescale: 60)
    func sourceTime(_ tick: Int) -> CMTime { CMTime(value: Int64(600 + tick), timescale: 60) }
    func luma(_ tick: Int) -> Int { 35 + (tick * 47) % 180 }
    func chroma(_ tick: Int) -> Int { 75 + (tick * 29) % 100 }

    for tick in ticks {
        // A camera pool may return the same surface on the next callback.
        CVPixelBufferLockBaseAddress(slot, [])
        for plane in 0..<2 {
            let bytes = CVPixelBufferGetBytesPerRowOfPlane(slot, plane) * CVPixelBufferGetHeightOfPlane(slot, plane)
            memset(CVPixelBufferGetBaseAddressOfPlane(slot, plane)!, Int32(plane == 0 ? luma(tick) : chroma(tick)), bytes)
        }
        // The sensor sees the same bright corner at opposite ends when the phone flips.
        let stride = CVPixelBufferGetBytesPerRowOfPlane(slot, 0)
        let base = CVPixelBufferGetBaseAddressOfPlane(slot, 0)!
        let markerX = landscape == .topLeft ? 20 : 260
        let markerY = landscape == .topLeft ? 10 : 130
        for row in markerY..<(markerY + 40) {
            memset(base.advanced(by: row * stride + markerX), 225, 40)
        }
        CVPixelBufferUnlockBaseAddress(slot, [])
        var timing = CMSampleTimingInfo(duration: period, presentationTimeStamp: sourceTime(tick), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: slot,
                  formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample else {
            throw BenchmarkFailure("Cannot generate test frame \(tick)")
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while try !writer.enqueue(sample) {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw BenchmarkFailure("Test writer stalled") }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }
    let end = sourceTime(ticks.last! + 1)
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
        writer.finish(at: end) { error in
            if let error { done.resume(throwing: error) } else { done.resume() }
        }
    }

    let movie = AVURLAsset(url: url)
    let duration = try await movie.load(.duration)
    guard abs(duration.seconds - Double(ticks.last! + 1) / 60) < 0.001,
          let track = try await movie.loadTracks(withMediaType: .video).first else {
        throw BenchmarkFailure("Unexpected movie duration or missing video track")
    }
    let reader = try AVAssetReader(asset: movie)
    let transform = try await track.load(.preferredTransform)
    guard transform == landscape.movieTransform(CMVideoFormatDescriptionGetDimensions(format)) else {
        throw BenchmarkFailure("Wrong landscape orientation in saved movie")
    }
    let generator = AVAssetImageGenerator(asset: movie)
    generator.appliesPreferredTrackTransform = true
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    let frame = try await generator.image(at: .zero).image
    let context = CIContext()
    let picture = CIImage(cgImage: frame)
    func brightness(_ x: Int, _ y: Int) -> Int {
        var rgba = [UInt8](repeating: 0, count: 4)
        context.render(picture, toBitmap: &rgba, rowBytes: 4,
                       bounds: CGRect(x: x, y: y, width: 1, height: 1), format: .RGBA8,
                       colorSpace: CGColorSpaceCreateDeviceRGB())
        return rgba.prefix(3).map(Int.init).reduce(0, +)
    }
    guard brightness(40, 150) > brightness(280, 30) + 180 else {
        throw BenchmarkFailure("The marker did not play back in the upper left")
    }
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    ])
    reader.add(output)
    guard reader.startReading() else { throw reader.error ?? BenchmarkFailure("Cannot decode test movie") }
    var index = 0
    while let sample = output.copyNextSampleBuffer() {
        guard index < ticks.count, let image = CMSampleBufferGetImageBuffer(sample) else {
            throw BenchmarkFailure("Unexpected extra or empty movie frame")
        }
        let tick = ticks[index], pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        CVPixelBufferLockBaseAddress(image, .readOnly)
        let y = Int(CVPixelBufferGetBaseAddressOfPlane(image, 0)!.load(as: UInt8.self))
        let uv = Int(CVPixelBufferGetBaseAddressOfPlane(image, 1)!.load(as: UInt8.self))
        CVPixelBufferUnlockBaseAddress(image, .readOnly)
        guard abs(pts - Double(tick) / 60) < 0.001,
              abs(y - luma(tick)) <= 3, abs(uv - chroma(tick)) <= 3 else {
            throw BenchmarkFailure("PTS or pixels changed at frame \(index), source tick \(tick)")
        }
        index += 1
    }
    guard reader.status == .completed, index == ticks.count else {
        throw reader.error ?? BenchmarkFailure("Decoded \(index) of \(ticks.count) frames")
    }
}

#if LIVE_WRITER_STANDALONE
@main private struct LiveWriterRegression {
    static func main() async throws {
        try await checkMovie(from: Array(0..<120))
        try await checkMovie(from: (0...60).filter { $0 != 31 })
        try await checkMovie(from: [0, 1, 2], landscape: .topRight)
        print("Passed both landscape orientations, upright marker playback, pixel and timestamp checks.")
    }
}
#else
import XCTest

final class LiveSwingMovieWriterTests: XCTestCase {
    func testRightLandscapeKeepsVideoUpright() async throws {
        XCTAssertEqual(CaptureLandscape(gravityX: -0.95, gravityY: 0.08), .topLeft)
        XCTAssertEqual(CaptureLandscape(gravityX: 0.95, gravityY: 0.08), .topRight)
        XCTAssertNil(CaptureLandscape(gravityX: 0.08, gravityY: 0.95))
        try await checkMovie(from: [0, 1, 2], landscape: .topRight)
    }
    func testTwoSecondSwingPreservesRecycledCameraPixelsAndCadence() async throws {
        try await checkMovie(from: Array(0..<120))
    }

    func testOneMissedExposureRetainsTheGap() async throws {
        try await checkMovie(from: (0...60).filter { $0 != 31 })
    }
}
#endif
