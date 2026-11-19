import AVFoundation
import CoreImage
import SwiftUI

struct SynchronizedVideoFrame {
    let image: CGImage
    let sourcePTS: Double
    let motionTime: Double
}

/// The decoded video sample is the clock for the displayed reconstruction.
/// A held video frame always holds its matching pose, including during seeks.
@MainActor
final class SynchronizedReplayModel: ObservableObject {
    let player = AVPlayer()
    let duration: Double
    @Published private(set) var frame: SynchronizedVideoFrame?
    @Published private(set) var time = 0.0
    @Published private(set) var speed = 0.25
    @Published private(set) var playing = false
    @Published private(set) var seeking = false
    @Published private(set) var error: String?
    @Published private(set) var cameraReset = 0
    var onFrame: ((SynchronizedVideoFrame) -> Void)?
    var onReady: (() -> Void)?
    var actualRate: Double { Double(player.rate) }
    var diagnosticState: String {
        "prepared=\(prepared), active=\(active), sceneReady=\(sceneIsReady), frame=\(String(describing: frame?.sourcePTS)), pending=\(String(describing: pendingSeek)), playerTime=\(player.currentTime().seconds), itemStatus=\(String(describing: player.currentItem?.status.rawValue)), itemError=\(String(describing: player.currentItem?.error)), indexed=\(String(describing: lastIndexedPTS)), requested=\(String(describing: lastRequestedPTS)), returned=\(String(describing: lastOutputPTS))"
    }
    private let motion: ReconstructedMotion
    private let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
    ])
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var transform = CGAffineTransform.identity
    private var sampleTimes: [Double] = []
    private var prepared = false
    private var active = false
    private var sceneIsReady = false
    private var reportedReady = false
    private var autoplayPending = true
    private var wantedPlaying = false
    private var atEnd = false
    private var lastOutputPTS: Double?
    private var lastRequestedPTS: Double?
    private var lastIndexedPTS: Double?
    private var seekGeneration = 0
    private var pendingSeek: (generation: Int, target: Double, expectedPTS: Double, completed: Bool, completedAt: TimeInterval?)?
    private var preparation: Task<Void, Never>?
    private var statusObservation: NSKeyValueObservation?
    private var endObservation: NSObjectProtocol?
    private var displayLink: CADisplayLink?
    private lazy var displayTarget = SynchronizedDisplayTarget(owner: self)
    private let schedulesDisplayLink: Bool

    init(url: URL, motion: ReconstructedMotion, duration: Double, sourceSampleTimes: [Double]? = nil, schedulesDisplayLink: Bool = true) {
        self.motion = motion; self.duration = max(0, duration)
        self.schedulesDisplayLink = schedulesDisplayLink
        player.isMuted = true
        player.actionAtItemEnd = .pause
        output.suppressesPlayerRendering = true
        preparation = Task { [weak self] in
            do {
                let metadata = try await Self.readVideo(url: url, sourceSampleTimes: sourceSampleTimes)
                try Task.checkCancellation()
                guard let self else { return }
                transform = metadata.transform; sampleTimes = metadata.times
                let item = AVPlayerItem(url: url)
                item.add(output)
                statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                    let status = item.status
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if status == .readyToPlay {
                            prepared = true
                            performSeek(pendingSeek?.target ?? 0)
                        } else if status == .failed { error = "The saved video could not be opened." }
                    }
                }
                endObservation = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.reachedEnd() }
                }
                player.replaceCurrentItem(with: item)
            } catch is CancellationError { }
            catch { self?.error = "The saved video could not be opened: \(error.localizedDescription)" }
        }
    }
    deinit {
        preparation?.cancel(); displayLink?.invalidate()
        if let endObservation { NotificationCenter.default.removeObserver(endObservation) }
    }

    // Normal capture already saves every decoded frame PTS, including frames
    // without a detected person. These are never the model's 240 Hz query times.
    // Standalone replay decodes its own index: compressed B-frame packets can
    // carry clipped/dependency timestamps that differ from displayed frames.
    nonisolated private static func readVideo(url: URL, sourceSampleTimes: [Double]?) async throws -> (transform: CGAffineTransform, times: [Double]) {
        try await Task.detached(priority: .userInitiated) {
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                throw NSError(domain: "FanLab.Replay", code: 1)
            }
            let size = try await track.load(.naturalSize)
            let preferred = try await track.load(.preferredTransform)
            let duration = try await asset.load(.duration)
            let transform = PoseProcessor.uprightTransform(size: size, trackTransform: preferred)
            if let times = sourceSampleTimes, !times.isEmpty,
               times.allSatisfy({ $0.isFinite && $0 >= 0 && $0 < duration.seconds }),
               zip(times, times.dropFirst()).allSatisfy({ $0.0 < $0.1 }) {
                return (transform, times)
            }
            let reader = try AVAssetReader(asset: asset)
            let samples = AVAssetReaderTrackOutput(track: track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ])
            samples.alwaysCopiesSampleData = false; reader.add(samples)
            guard reader.startReading() else { throw reader.error ?? NSError(domain: "FanLab.Replay", code: 2) }
            var times: [Double] = []
            while let sample = samples.copyNextSampleBuffer() {
                try Task.checkCancellation()
                let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[String: Any]]
                if attachments?.first?[kCMSampleAttachmentKey_DoNotDisplay as String] as? Bool == true { continue }
                let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                if pts.isFinite, pts >= 0, pts < duration.seconds { times.append(pts) }
            }
            if reader.status == .failed { throw reader.error ?? NSError(domain: "FanLab.Replay", code: 3) }
            guard !times.isEmpty else { throw NSError(domain: "FanLab.Replay", code: 4) }
            return (transform, times.sorted())
        }.value
    }

    func sceneReady() { sceneIsReady = true; startIfReady() }
    func activate() {
        active = true
        if schedulesDisplayLink, displayLink == nil {
            let link = CADisplayLink(target: displayTarget, selector: #selector(SynchronizedDisplayTarget.tick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            link.add(to: .main, forMode: .common); displayLink = link
        }
        refreshFrame(); startIfReady()
    }
    func deactivate() {
        active = false; pause()
        displayLink?.invalidate(); displayLink = nil
    }
    func pause() {
        autoplayPending = false; wantedPlaying = false
        player.pause(); playing = false
        refreshFrame()
    }
    func toggle() {
        autoplayPending = false
        if wantedPlaying || playing { pause(); return }
        wantedPlaying = true
        if error != nil {
            performSeek(time)
        } else if atEnd || time >= duration {
            performSeek(0)
        } else { startIfReady() }
    }
    func seek(_ value: Double) {
        guard value.isFinite else { return }
        autoplayPending = false; wantedPlaying = false
        performSeek(min(duration, max(0, value)))
    }
    func changeSpeed(_ value: Double) {
        guard [0.25, 0.5, 1.0].contains(value) else { return }
        speed = value
        if playing { player.rate = Float(value) }
    }
    func resetView() { cameraReset += 1 }

    private func startIfReady() {
        guard active, prepared, sceneIsReady, frame != nil, !seeking else { return }
        if !reportedReady { reportedReady = true; onReady?() }
        if autoplayPending { autoplayPending = false; wantedPlaying = true }
        guard wantedPlaying, !atEnd else { return }
        player.playImmediately(atRate: Float(speed)); playing = true
    }
    private func sample(at time: Double) -> Double {
        var low = 0, high = sampleTimes.count
        while low < high {
            let mid = (low + high) / 2
            if sampleTimes[mid] <= time { low = mid + 1 } else { high = mid }
        }
        return sampleTimes[max(0, low - 1)]
    }
    private static func seekTime(_ seconds: Double) -> CMTime {
        // CMTime(seconds:preferredTimescale:) truncates. Keep an exact frame
        // boundary from rounding backward into its preceding sample. The
        // requested clock position changes by at most one nanosecond, including
        // when an exactly representable boundary needs an interior seek.
        CMTime(value: Int64(floor(seconds * 1_000_000_000)) + 1, timescale: 1_000_000_000)
    }
    private func requestTime(insideFrameAt pts: Double) -> CMTime {
        let end = sampleTimes.first(where: { $0 > pts }) ?? duration
        // Query inside the decoded interval. Even exactly representable seek
        // boundaries can land on the previous frame after internal timescale
        // conversions. This does not advance the player's requested clock.
        let margin = min(0.00001, max(0, end - pts) / 4)
        return Self.seekTime(pts + margin)
    }
    private func performSeek(_ target: Double) {
        error = nil
        player.pause(); playing = false; atEnd = target >= duration
        seekGeneration += 1
        let generation = seekGeneration
        seeking = true; time = target
        let expected = prepared ? sample(at: min(target, duration)) : target
        lastIndexedPTS = expected
        pendingSeek = (generation, target, expected, false, nil)
        guard prepared else { return }
        player.currentItem?.cancelPendingSeeks()
        player.seek(to: Self.seekTime(target >= duration ? expected : target), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] completed in
            Task { @MainActor [weak self] in
                guard let self, pendingSeek?.generation == generation else { return }
                guard completed else {
                    self.pendingSeek = nil; seeking = false; wantedPlaying = false; autoplayPending = false
                    error = "The video could not move to that position. Press Play to retry."
                    return
                }
                pendingSeek?.completed = true
                pendingSeek?.completedAt = ProcessInfo.processInfo.systemUptime
                refreshFrame()
            }
        }
    }

    /// Both surfaces consume this one frame delivery in a single UI transaction.
    /// No new video buffer means no new skeleton pose.
    func refreshFrame(hostTime: CFTimeInterval? = nil) {
        guard prepared, active else { return }
        if let pendingSeek, !pendingSeek.completed { return }
        if let pendingSeek, let completedAt = pendingSeek.completedAt,
           ProcessInfo.processInfo.systemUptime - completedAt > 3,
           frame.map({ abs($0.sourcePTS - pendingSeek.expectedPTS) > 0.001 }) ?? true {
            player.pause(); wantedPlaying = false; playing = false; autoplayPending = false
            self.pendingSeek = nil; seeking = false
            error = String(format: "The video frame at %.2f seconds is unavailable. Press Play to retry or choose another position.", pendingSeek.target)
            return
        }
        let requested: CMTime
        if let pendingSeek { requested = requestTime(insideFrameAt: pendingSeek.expectedPTS) }
        else if let hostTime, playing { requested = output.itemTime(forHostTime: hostTime) }
        else { requested = player.currentTime() }
        lastRequestedPTS = requested.seconds
        if output.hasNewPixelBuffer(forItemTime: requested) {
            var displayed = CMTime.invalid
            if let buffer = output.copyPixelBuffer(forItemTime: requested, itemTimeForDisplay: &displayed), displayed.seconds.isFinite {
                let pts = displayed.seconds
                lastOutputPTS = pts
                if let pendingSeek, abs(pts - pendingSeek.expectedPTS) > 0.001 { return }
                autoreleasepool {
                    var image = CIImage(cvPixelBuffer: buffer).transformed(by: transform)
                    let extent = image.extent
                    image = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
                    let scale = min(1, 1280 / max(extent.width, extent.height))
                    image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                    if let cgImage = context.createCGImage(image, from: image.extent) {
                        let elapsed = min(motion.times.last ?? 0, max(motion.times.first ?? 0, pts - motion.sourceTimeOrigin))
                        let next = SynchronizedVideoFrame(image: cgImage, sourcePTS: pts, motionTime: elapsed)
                        onFrame?(next)
                        frame = next
                    }
                }
            }
        }
        if let pendingSeek, let frame, abs(frame.sourcePTS - pendingSeek.expectedPTS) <= 0.001 {
            time = pendingSeek.target
            self.pendingSeek = nil; seeking = false
            startIfReady()
        } else if playing {
            let clock = player.currentTime().seconds
            if clock.isFinite { time = min(duration, max(0, clock)) }
        }
    }
    private func reachedEnd() {
        guard pendingSeek == nil else { return }
        // A final sample can be shorter than one display interval. Decode it
        // explicitly instead of leaving a penultimate frame at the end boundary.
        wantedPlaying = false; autoplayPending = false
        performSeek(duration)
    }
}

@MainActor
private final class SynchronizedDisplayTarget: NSObject {
    weak var owner: SynchronizedReplayModel?
    init(owner: SynchronizedReplayModel) { self.owner = owner }
    @objc func tick(_ link: CADisplayLink) { owner?.refreshFrame(hostTime: link.targetTimestamp) }
}
