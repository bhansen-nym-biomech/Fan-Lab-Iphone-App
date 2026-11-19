import Foundation
import AVFoundation
import CoreVideo
import CoreImage

@MainActor
private final class Trial {
    let player = AVPlayer()
    let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
    ])
    let item: AVPlayerItem
    var events: [[String: Any]] = []
    let start = ContinuousClock.now
    init(url: URL) {
        item = AVPlayerItem(url: url)
        player.isMuted = true
        player.actionAtItemEnd = .pause
        output.suppressesPlayerRendering = true
        item.add(output)
        player.replaceCurrentItem(with: item)
    }
    func seconds() -> Double {
        let time = start.duration(to: .now).components
        return Double(time.seconds) + Double(time.attoseconds) / 1e18
    }
    func log(_ type: String, _ fields: [String: Any] = [:]) {
        var event = fields
        event["event"] = type
        event["elapsed"] = seconds()
        let clock = player.currentTime().seconds
        event["clock"] = clock.isFinite ? clock as Any : "invalid"
        events.append(event)
        print(type, event)
    }
    func ready() async -> Bool {
        for _ in 0..<500 {
            if item.status == .readyToPlay { log("ready"); return true }
            if item.status == .failed { log("failed", ["error": String(describing: item.error)]); return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        log("ready timeout"); return false
    }
    func seek(_ time: Double) async {
        player.pause()
        let complete = await withCheckedContinuation { continuation in
            player.seek(to: CMTime(seconds: time, preferredTimescale: 1_000_000), toleranceBefore: .zero, toleranceAfter: .zero) {
                continuation.resume(returning: $0)
            }
        }
        log("seek", ["target": time, "complete": complete])
    }
    func preroll() async {
        let complete = await withCheckedContinuation { continuation in
            player.preroll(atRate: 1) { continuation.resume(returning: $0) }
        }
        log("preroll", ["complete": complete])
    }
    func poll(_ requested: Double?, unconditional: Bool = false, iterations: Int = 100) async -> Bool {
        for index in 0..<iterations {
            let time = requested.map { CMTime(seconds: $0, preferredTimescale: 1_000_000) } ?? player.currentTime()
            let isNew = output.hasNewPixelBuffer(forItemTime: time)
            if isNew || unconditional {
                var displayed = CMTime.invalid
                let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &displayed)
                if buffer != nil || isNew {
                    log("copy", ["poll": index, "requested": time.seconds, "hasNew": isNew,
                                  "buffer": buffer != nil,
                                  "displayedPTS": displayed.seconds.isFinite ? displayed.seconds as Any : "invalid",
                                  "displayedValue": displayed.value, "displayedScale": displayed.timescale])
                }
                if let buffer {
                    CVPixelBufferLockBaseAddress(buffer, .readOnly)
                    let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
                    let stride = CVPixelBufferGetBytesPerRow(buffer)
                    let bytes = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
                    var sum = 0.0, count = 0, maximum = 0
                    for y in Swift.stride(from: 0, to: height, by: 8) {
                        for x in Swift.stride(from: 0, to: width, by: 8) {
                            for channel in 0..<3 {
                                let value = Int(bytes[y * stride + x * 4 + channel])
                                sum += Double(value); count += 1; maximum = max(maximum, value)
                            }
                        }
                    }
                    CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
                    let context = CIContext(options: [.cacheIntermediates: false])
                    let image = CIImage(cvPixelBuffer: buffer)
                    let cgImage = context.createCGImage(image, from: image.extent)
                    log("pixels", ["width": width, "height": height, "meanRGBByte": sum / Double(count),
                                   "maximumRGBByte": maximum, "coreImageProducedCGImage": cgImage != nil])
                    return true
                }
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        log("copy timeout", ["requested": requested as Any? ?? "currentTime", "unconditional": unconditional])
        return false
    }
}

@main
struct DiagnoseReplayOutput {
    @MainActor static func main() async throws {
        var url = URL(fileURLWithPath: CommandLine.arguments[1])
        let destination = URL(fileURLWithPath: CommandLine.arguments[2])
        if CommandLine.arguments.contains("--double-trim") {
            let trimmed = destination.deletingLastPathComponent().appendingPathComponent("ReplayFixture.second-trim.mov")
            if FileManager.default.fileExists(atPath: trimmed.path) { try FileManager.default.removeItem(at: trimmed) }
            let export = AVAssetExportSession(asset: AVURLAsset(url: url), presetName: AVAssetExportPresetPassthrough)!
            export.outputURL = trimmed; export.outputFileType = .mov
            export.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: 2, preferredTimescale: 600))
            await export.export()
            guard export.status == .completed else { throw export.error! }
            url = trimmed
        }
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let track = try await asset.loadTracks(withMediaType: .video).first!
        let reader = try AVAssetReader(asset: asset)
        if !CommandLine.arguments.contains("--reader-default-range") {
            reader.timeRange = CMTimeRange(start: .zero, duration: duration)
        }
        let settings: [String: Any]? = CommandLine.arguments.contains("--reader-decoded")
            ? [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange] : nil
        let samples = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(samples); reader.startReading()
        var compressed: [[String: Any]] = []
        while let sample = samples.copyNextSampleBuffer() {
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            let dts = CMSampleBufferGetDecodeTimeStamp(sample)
            compressed.append(["pts": pts.seconds.isFinite ? pts.seconds as Any : "invalid", "ptsValue": pts.value, "scale": pts.timescale,
                               "dts": dts.seconds.isFinite ? dts.seconds as Any : "invalid"])
        }
        var trials: [[String: Any]] = []
        let indexedPTS = compressed.compactMap { $0["pts"] as? Double }.filter { $0 >= 0 && $0 < duration.seconds }.sorted()
        for name in ["paused-indexed-start", "paused-zero", "paused-unconditional-zero", "paused-inside-first-frame", "preroll-zero", "play-then-seek-zero", "paused-between-frame", "play-from-zero"] {
            print("TRIAL", name)
            let trial = Trial(url: url)
            guard await trial.ready() else {
                trials.append(["name": name, "copiedFrame": false, "events": trial.events]); continue
            }
            let target = name == "paused-between-frame" ? 0.57 : 0
            await trial.seek(target)
            if name == "preroll-zero" { await trial.preroll() }
            if name == "play-then-seek-zero" {
                trial.player.playImmediately(atRate: 0.25)
                _ = await trial.poll(nil)
                try? await Task.sleep(for: .milliseconds(250))
                await trial.seek(0)
            }
            if name == "play-from-zero" { trial.player.playImmediately(atRate: 0.25) }
            let requested: Double? = name == "paused-indexed-start" ? indexedPTS.first :
                name == "paused-inside-first-frame" ? 0.001 :
                name == "paused-between-frame" ? 34.0 / 60 :
                name == "play-from-zero" ? nil : 0
            let success = await trial.poll(requested, unconditional: name == "paused-unconditional-zero")
            trial.player.pause()
            trials.append(["name": name, "copiedFrame": success, "events": trial.events])
            trial.player.replaceCurrentItem(with: nil)
        }
        let result: [String: Any] = ["source": url.path, "duration": duration.seconds,
            "readerUsesExplicitRange": !CommandLine.arguments.contains("--reader-default-range"), "indexedPTS": indexedPTS,
            "readerDecodesFrames": CommandLine.arguments.contains("--reader-decoded"),
            "host": ProcessInfo.processInfo.operatingSystemVersionString, "compressedSamples": compressed, "trials": trials]
        try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: destination)
    }
}
