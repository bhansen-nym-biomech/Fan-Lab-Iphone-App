import Foundation
import AVFoundation
import CoreVideo

@main
struct DiagnoseReplayBoundaries {
    static func nativeTime(_ seconds: Double) -> CMTime {
        CMTime(value: Int64(floor(seconds * 1_000_000_000)) + 1, timescale: 1_000_000_000)
    }
    @MainActor static func main() async throws {
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        let destination = URL(fileURLWithPath: CommandLine.arguments[2])
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let track = try await asset.loadTracks(withMediaType: .video).first!
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: .zero, duration: duration)
        let samples = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        ])
        samples.alwaysCopiesSampleData = false
        reader.add(samples); reader.startReading()
        var pts: [Double] = []
        while let sample = samples.copyNextSampleBuffer() {
            let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            if time.isFinite && time >= 0 && time < duration.seconds { pts.append(time) }
        }
        pts.sort()
        let player = AVPlayer()
        player.isMuted = true
        player.actionAtItemEnd = .pause
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        output.suppressesPlayerRendering = true
        let item = AVPlayerItem(url: url)
        item.add(output); player.replaceCurrentItem(with: item)
        for _ in 0..<500 {
            if item.status != .unknown { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard item.status == .readyToPlay else { throw item.error ?? NSError(domain: "Diagnostic", code: 1) }
        let targets = [0, 1.0 / 60 - 1e-8, 1.0 / 60, 0.57, 0.57, 0.55, 1, 1.9, 119.0 / 60, 0]
        var results: [[String: Any]] = []
        var retainedPTS: Double?
        for target in targets {
            let expected = pts.last(where: { $0 <= target }) ?? pts[0]
            let end = pts.first(where: { $0 > expected }) ?? duration.seconds
            let query = nativeTime(expected + min(0.00001, max(0, end - expected) / 4))
            let seekTime = nativeTime(target)
            player.pause(); item.cancelPendingSeeks()
            let completed = await withCheckedContinuation { continuation in
                player.seek(to: seekTime, toleranceBefore: .zero, toleranceAfter: .zero) {
                    continuation.resume(returning: $0)
                }
            }
            var returned: [Double] = []
            var success = false, reused = false, polls = 0
            for index in 0..<300 {
                polls = index + 1
                if output.hasNewPixelBuffer(forItemTime: query) {
                    var displayed = CMTime.invalid
                    if output.copyPixelBuffer(forItemTime: query, itemTimeForDisplay: &displayed) != nil,
                       displayed.seconds.isFinite {
                        returned.append(displayed.seconds)
                        if abs(displayed.seconds - expected) <= 0.001 {
                            retainedPTS = displayed.seconds
                            success = true
                            break
                        }
                    }
                }
                if let retainedPTS, abs(retainedPTS - expected) <= 0.001 {
                    success = true; reused = true; break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let clock = player.currentTime().seconds
            let result: [String: Any] = ["target": target, "seekTime": seekTime.seconds,
                "expectedPTS": expected, "queryTime": query.seconds, "seekCompleted": completed,
                "returnedPTS": returned, "retainedPTS": retainedPTS as Any? ?? NSNull(),
                "usedRetainedFrame": reused, "accepted": success, "polls": polls,
                "playerClock": clock, "clockError": clock - target]
            results.append(result)
            print(result)
        }
        let report: [String: Any] = ["source": url.path, "host": ProcessInfo.processInfo.operatingSystemVersionString,
            "indexedPTS": pts, "seekRule": "floor(seconds*1e9)+1 nanosecond",
            "queryRule": "seekTime(expectedPTS + min(10 microseconds, decoded interval/4))",
            "sequentialResults": results]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: destination)
    }
}
