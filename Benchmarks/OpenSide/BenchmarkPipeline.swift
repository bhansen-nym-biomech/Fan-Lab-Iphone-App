import Foundation
import AVFoundation
import CoreImage
import CoreML
import QuartzCore

struct BenchmarkFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

struct BenchmarkConfiguration: Decodable {
    let packageRelease: String
    let packageManifestSHA256: String
    let matchLibraryManifestSHA256: String?
    let videoName: String?
    let fixtureDirectory: String?
    let battingSide: String
    let inferenceProfileVersion: Int?
    static func load() throws -> Self {
        try JSONDecoder().decode(Self.self, from: Data(contentsOf: resource("benchmark-config", "json")))
    }
}

func resource(_ name: String, _ ext: String) throws -> URL {
    guard let url = Bundle.main.url(forResource: name, withExtension: ext) else {
        throw BenchmarkFailure("Missing private resource: \(name).\(ext). Regenerate the benchmark project.")
    }
    return url
}

struct BenchmarkMotion: Codable {
    let time_seconds: [Double]
    let positions: [Float]
    let bases: [Float]
    let bat: RigidBatTrack
    let batConstraintSeconds: Double
    var bat_positions: [Float] { bat.positions }
    let embedding: [Float]
    init(_ replay: SwingReplay) throws {
        time_seconds = replay.timeSeconds; positions = replay.positions; bases = replay.bases
        let start = CACurrentMediaTime()
        bat = try RigidBatTrack(positions: replay.batPositions)
        batConstraintSeconds = CACurrentMediaTime() - start
        embedding = replay.embedding
        try validate()
    }
    private enum CodingKeys: String, CodingKey { case time_seconds, positions, bases, bat_positions, embedding }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(SwingReplay(timeSeconds: fields.decode([Double].self, forKey: .time_seconds),
                                  positions: fields.decode([Float].self, forKey: .positions),
                                  bases: fields.decode([Float].self, forKey: .bases),
                                  batPositions: fields.decode([Float].self, forKey: .bat_positions),
                                  embedding: fields.decode([Float].self, forKey: .embedding)))
    }
    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(time_seconds, forKey: .time_seconds)
        try fields.encode(positions, forKey: .positions)
        try fields.encode(bases, forKey: .bases)
        try fields.encode(bat.positions, forKey: .bat_positions)
        try fields.encode(embedding, forKey: .embedding)
    }
    private func validate() throws {
        let count = time_seconds.count
        guard count > 1, positions.count == count * 78, bases.count == count * 234,
              bat_positions.count == count * 6, embedding.count == 2048,
              time_seconds.allSatisfy(\.isFinite), positions.allSatisfy(\.isFinite),
              bases.allSatisfy(\.isFinite), embedding.allSatisfy(\.isFinite),
              zip(time_seconds, time_seconds.dropFirst()).allSatisfy({ abs($1 - $0 - 1/240.0) < 1e-6 }) else {
            throw BenchmarkFailure("Candidate returned invalid 240 Hz motion/embedding.")
        }
    }

    func sceneBat(low: Int, high: Int, fraction: Float) -> (knob: SIMD3<Float>, tip: SIMD3<Float>) {
        let (knob, tip) = bat.sample(low: low, high: high, fraction: fraction)
        return (SIMD3(knob.x, knob.z, -knob.y), SIMD3(tip.x, tip.z, -tip.y))
    }
}

struct BenchmarkCompletion {
    let motion: BenchmarkMotion
    let origin: Double
    var metrics: [String: Double]
    let frameCount: Int
    let mode: String
    let warmth: String
    let source: String
    let battingSide: String
    var videoReplay: SwingVideoReplay? = nil
    var capturedNickname: String?
}

/// Called on one background serial worker. Profiled builds wrap the same model operations.
final class BenchmarkPipeline {
    private var engine: SwingReconstruction?
    private var completedVideoRuns = 0
    private var completedFixtureRuns = 0
    private let context = CIContext(options: [.cacheIntermediates: false])
    private lazy var profilesInference = (try? BenchmarkConfiguration.load())?.inferenceProfileVersion == 1

    func load() throws -> Double {
        guard engine == nil else { return 0 }
        let start = CACurrentMediaTime()
        engine = try SwingReconstruction(hitterURL: resource("R2Hitter", "mlmodelc"),
            bodyURL: resource("RTMPoseL", "mlmodelc"), batURL: resource("R2Bat", "mlmodelc"),
            redshiftURL: resource("RedshiftSwingPhone", "mlmodelc"), scalerURL: resource("scaler", "json"),
            schemaURL: resource("schema", "json"))
        return CACurrentMediaTime() - start
    }

    func video(url: URL, count: Int, side: String, capture: CapturedBenchmark? = nil,
               sample: FilmRoomSample? = nil, onProgress: ((SwingProcessingPhase) -> Void)? = nil) throws -> BenchmarkCompletion {
        let clipReady = capture?.fileReady ?? CACurrentMediaTime()
        return try InferenceProfile.collect(enabled: profilesInference) {
            try reconstructVideo(url: url, count: count, side: side, capture: capture,
                                 sample: sample, clipReady: clipReady, onProgress: onProgress)
        }
    }

    private func reconstructVideo(url: URL, count: Int, side: String, capture: CapturedBenchmark?,
                                  sample: FilmRoomSample?, clipReady: Double,
                                  onProgress: ((SwingProcessingPhase) -> Void)?) throws -> BenchmarkCompletion {
        let supportedCount = sample.map { $0.frameCount == count && count >= 2 && capture == nil } ?? [60,120].contains(count)
        guard supportedCount, let battingSide = SwingBattingSide(rawValue: side) else {
            throw BenchmarkFailure("Use 60 or 120 source frames and side R or L.")
        }
        // Load separately before a saved-video timing boundary. Live capture preloads first.
        let loadSeconds = try load()
        let origin = capture?.lastFrameArrival ?? CACurrentMediaTime()
        let decodeStart = CACurrentMediaTime()
        guard let engine else { throw BenchmarkFailure("Engine unavailable") }
        defer { engine.cancel() }
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .video).first else { throw BenchmarkFailure("No video track") }
        let transform = track.preferredTransform
        let size = track.naturalSize
        let rect = CGRect(origin: .zero, size: size).applying(transform).standardized
        // AV tracks use top-left coordinates; Core Image uses bottom-left.
        let uprightTransform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: size.height)
            .concatenating(transform)
            .concatenating(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: -rect.minX, ty: rect.maxY))
        let duration = asset.duration.seconds
        let width = Int(abs(rect.width).rounded()), height = Int(abs(rect.height).rounded())
        guard width > 0, height > 0 else { throw BenchmarkFailure("Invalid upright frame size") }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? BenchmarkFailure("Reader failed") }
        defer { reader.cancelReading() }
        try engine.begin(side: battingSide, width: width, height: height)
        var firstPTS = 0.0, lastPTS = -Double.infinity, frames = 0
        var videoFrames: [SwingVideoFrame] = []
        videoFrames.reserveCapacity(count)
        var trackingSeconds = 0.0, bodyPoints = 0, batTips = 0
        func record(_ observation: SwingObservation) {
            videoFrames.append(SwingVideoFrame(observation, width: width, height: height))
            bodyPoints += observation.valid.prefix(12).filter { $0 }.count
            if observation.valid[12] { batTips += 1 }
        }
        var upright: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &upright)
        guard status == kCVReturnSuccess, let upright else { throw BenchmarkFailure("Cannot allocate upright buffer") }
        let readWholeClip = sample != nil
        var readerSamples = 0, excludedSamples = 0
        while readWholeClip || frames < count {
            guard let buffer = InferenceProfile.measure(.readerNextBuffer, { output.copyNextSampleBuffer() }) else { break }
            readerSamples += 1
            try autoreleasepool {
                let pts = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
                let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[String: Any]]
                guard attachments?.first?[kCMSampleAttachmentKey_DoNotDisplay as String] as? Bool != true,
                      pts >= 0, pts < duration else { excludedSamples += 1; return }
                guard pts.isFinite, pts > lastPTS, let raw = CMSampleBufferGetImageBuffer(buffer) else {
                    throw BenchmarkFailure("Non-increasing PTS or missing decoded frame")
                }
                if frames == 0 { firstPTS = pts }
                InferenceProfile.measure(.uprightRender) {
                    let image = CIImage(cvPixelBuffer: raw).transformed(by: uprightTransform)
                    context.render(image, to: upright, bounds: CGRect(x: 0, y: 0, width: width, height: height),
                                   colorSpace: CGColorSpaceCreateDeviceRGB())
                }
                let trackingStart = CACurrentMediaTime()
                #if METSMOCAP_BAT_BATCH_FOUR
                let observations = try engine.appendForBatBatch(uprightBGRA: upright, presentationSeconds: pts)
                trackingSeconds += CACurrentMediaTime() - trackingStart
                for observation in observations { record(observation) }
                #else
                let observation = try engine.append(uprightBGRA: upright, presentationSeconds: pts)
                trackingSeconds += CACurrentMediaTime() - trackingStart
                record(observation)
                #endif
                lastPTS = pts; frames += 1
                #if METSMOCAP_BAT_BATCH_FOUR
                if !observations.isEmpty { onProgress?(.tracking(frames: videoFrames.count, total: max(frames, count))) }
                #else
                if frames == 1 || frames.isMultiple(of: 5) || frames == count {
                    onProgress?(.tracking(frames: frames, total: max(frames, count)))
                }
                #endif
            }
        }
        if readWholeClip {
            guard reader.status == .completed else { throw reader.error ?? BenchmarkFailure("Film Room clip did not finish decoding") }
            guard frames >= 2 else { throw BenchmarkFailure("Film Room clip has fewer than two displayable frames") }
        } else if frames != count {
            throw reader.error ?? BenchmarkFailure("Video has only \(frames) frames; requested \(count)")
        }
        #if METSMOCAP_BAT_BATCH_FOUR
        let tailStart = CACurrentMediaTime()
        let tail = try autoreleasepool { try engine.flushBatBatch() }
        trackingSeconds += CACurrentMediaTime() - tailStart
        for observation in tail { record(observation) }
        guard videoFrames.count == frames else { throw BenchmarkFailure("Bat batching lost a displayable frame") }
        #endif
        onProgress?(.reconstructing(frames: frames))
        let finishStart = CACurrentMediaTime()
        let motion = try BenchmarkMotion(engine.finish())
        let finishEnd = CACurrentMediaTime()
        let warmth = completedVideoRuns == 0 ? "first-prediction" : "reused-detectors-after-completed-swing"
        completedVideoRuns += 1
        var metrics: [String: Double] = ["detector_constructor_load_seconds": loadSeconds,
            "clip_to_reconstruction_seconds": finishEnd-clipReady,
            "input_to_reconstruction_seconds": finishEnd-origin,
            "decode_and_track_seconds": finishStart-decodeStart,
            "tracking_seconds": trackingSeconds, "finish_including_redshift_load_seconds": finishEnd-finishStart,
            "bat_length_constraint_seconds": motion.batConstraintSeconds,
            "source_first_pts": firstPTS, "source_last_pts": lastPTS, "source_duration_seconds": lastPTS-firstPTS,
            "source_width": Double(width), "source_height": Double(height),
            "body_point_availability": Double(bodyPoints)/Double(frames*12), "bat_tip_frames": Double(batTips)]
        if let sample {
            metrics["source_encoded_frames"] = Double(sample.frames)
            metrics["source_expected_display_frames"] = Double(sample.frameCount)
            metrics["reader_sample_buffers"] = Double(readerSamples)
            metrics["reader_excluded_buffers"] = Double(excludedSamples)
        }
        if let capture {
            metrics["last_frame_to_file_ready_seconds"] = capture.fileReady-capture.lastFrameArrival
            metrics["capture_interval_seconds"] = capture.duration
            metrics["capture_dropped_frames"] = Double(capture.droppedFrames)
            metrics.merge(capture.exposureMetrics) { _, measured in measured }
        }
        return BenchmarkCompletion(motion: motion, origin: origin, metrics: metrics, frameCount: frames,
            mode: capture == nil ? "saved-video-postcapture-proxy" : "live-camera-end-of-input",
            warmth: warmth, source: url.lastPathComponent, battingSide: side,
            videoReplay: SwingVideoReplay(url: url, frames: videoFrames,
                                          aspectRatio: CGFloat(width) / CGFloat(height)))
    }

    func fixture(_ name: String) throws -> BenchmarkCompletion {
        try InferenceProfile.collect(enabled: profilesInference) { try reconstructFixture(name) }
    }

    private func reconstructFixture(_ name: String) throws -> BenchmarkCompletion {
        struct Clip: Decodable {
            struct Video: Decodable { let width: Int; let height: Int }
            let video: Video; let batting_side: String; let time_seconds: [Double]
            let xy: [[[Double]]]; let valid: [[Bool]]
        }
        struct Schema: Decodable {
            struct Output: Decodable { let opposite_indices: [Int] }
            let output: Output
        }
        guard let index = Int(name), index > 0, let root = Bundle.main.resourceURL else {
            throw BenchmarkFailure("Invalid fixture")
        }
        let directory = root.appendingPathComponent("field", isDirectory: true)
        let inputs = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(".input.json") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard index <= inputs.count else { throw BenchmarkFailure("Fixture input is missing") }
        let clip = try JSONDecoder().decode(Clip.self, from: Data(contentsOf: inputs[index - 1]))
        let schema = try JSONDecoder().decode(Schema.self, from: Data(contentsOf: resource("schema", "json")))
        let origin = CACurrentMediaTime()
        let grid = try PhoneSwingGrid.resample(time: clip.time_seconds, xy: clip.xy, valid: clip.valid)
        let output = try HittingEndpoints.predict(compiledModelURL: resource("RedshiftSwingPhone", "mlmodelc"),
            scalerURL: resource("scaler", "json"), xy: grid.xy, valid: grid.valid, timestamps: grid.time,
            queryElapsed: grid.time, imageWidth: clip.video.width, imageHeight: clip.video.height,
            battingSide: clip.batting_side, restoreOriginalSide: true, oppositeIndices: schema.output.opposite_indices)
        let motion = try BenchmarkMotion(SwingReplay(timeSeconds: grid.time, positions: output.positions,
            bases: output.bases, batPositions: output.batPositions, embedding: output.embedding))
        let warmth = completedFixtureRuns == 0 ? "first-prediction" : "repeated-redshift-load-and-prediction"
        completedFixtureRuns += 1
        return BenchmarkCompletion(motion: motion, origin: origin,
            metrics: ["input_to_reconstruction_seconds": CACurrentMediaTime()-origin,
                      "bat_length_constraint_seconds": motion.batConstraintSeconds],
            frameCount: clip.time_seconds.count, mode: "fixture-2d-to-3d-only", warmth: warmth, source: name, battingSide: clip.batting_side)
    }
}
