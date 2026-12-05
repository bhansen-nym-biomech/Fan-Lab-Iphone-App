import AVFoundation
import SwiftUI

/// Written only by explicit benchmark launches, after all measured stages have finished.
struct TrackingAuditFrame: Encodable {
    let pts: Double
    let joints: [CGPoint?]
    let tip: CGPoint?
    let knob: CGPoint?
}

/// Observations in normalized, upright source-image coordinates, before 3D reconstruction.
struct SwingVideoFrame: Codable {
    struct Bat: Codable {
        let knob: CGPoint
        let tip: CGPoint
    }

    let presentationSeconds: Double
    let joints: [CGPoint?]
    let bat: Bat?

    init(_ observation: SwingObservation, width: Int, height: Int) {
        presentationSeconds = observation.presentationSeconds
        joints = observation.xy.prefix(12).enumerated().map { index, coordinates in
            guard observation.valid[index], coordinates[0].isFinite, coordinates[1].isFinite else { return nil }
            return CGPoint(x: coordinates[0], y: coordinates[1])
        }
        func normalized(_ p: CGPoint) -> CGPoint {
            CGPoint(x: p.x / CGFloat(width), y: p.y / CGFloat(height))
        }
        if let pair = observation.batPixels, pair.terminalKnob.x.isFinite, pair.terminalKnob.y.isFinite,
           pair.barrelTip.x.isFinite, pair.barrelTip.y.isFinite {
            bat = Bat(knob: normalized(pair.terminalKnob), tip: normalized(pair.barrelTip))
        } else {
            bat = nil
        }
    }
}

/// The pipeline constructs this after decoding at least two ordered, displayable frames.
/// The URL points to the original take, its archived copy, or a bundled Film Room clip.
struct SwingVideoReplay {
    let url: URL
    let frames: [SwingVideoFrame]
    let aspectRatio: CGFloat
    var firstPTS: Double { frames[0].presentationSeconds }
    var lastPTS: Double { frames[frames.count - 1].presentationSeconds }
    var duration: Double { lastPTS - firstPTS }

    // A video frame remains on screen until the next presentation timestamp.
    func frame(at seconds: Double) -> SwingVideoFrame? {
        guard seconds.isFinite, seconds >= firstPTS else { return nil }
        var lo = 0, hi = frames.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if frames[mid].presentationSeconds <= seconds { lo = mid + 1 } else { hi = mid }
        }
        return frames[lo - 1]
    }
}

extension FavoriteMetTrackingQuality {
    static func retakeReason(for replay: SwingVideoReplay?) -> String? {
        guard let replay else { return "Tracking is unavailable for this swing. Take another swing." }
        return retakeReason(frames: replay.frames.map { ($0.presentationSeconds, $0.joints, $0.bat?.tip) },
                            aspectRatio: Double(replay.aspectRatio))
    }
}

struct SwingVideoOverlay: UIViewRepresentable {
    let player: AVPlayer
    let replay: SwingVideoReplay
    let showOverlay: Bool

    func makeUIView(context: Context) -> SwingVideoSurface { SwingVideoSurface() }
    func updateUIView(_ view: SwingVideoSurface, context: Context) {
        view.configure(player: player, replay: replay, showOverlay: showOverlay)
    }
    static func dismantleUIView(_ view: SwingVideoSurface, coordinator: Void) { view.detach() }
}

final class SwingVideoSurface: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    private var videoLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    private let overlay = TrackingCanvas()
    private var observer: Any?
    private var rectObservation: NSKeyValueObservation?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        videoLayer.videoGravity = .resizeAspect
        isUserInteractionEnabled = false
        overlay.backgroundColor = .clear
        overlay.isOpaque = false
        addSubview(overlay)
        rectObservation = videoLayer.observe(\.videoRect, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.refreshOverlay() }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    func configure(player: AVPlayer, replay: SwingVideoReplay, showOverlay: Bool) {
        overlay.replay = replay
        overlay.isHidden = !showOverlay
        if videoLayer.player !== player {
            detach()
            videoLayer.player = player
        }
        if showOverlay, observer == nil {
            observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 120),
                                                      queue: .main) { [weak self] _ in
                self?.refreshOverlay()
            }
            refreshOverlay()
        } else if !showOverlay, let observer {
            player.removeTimeObserver(observer)
            self.observer = nil
        }
    }

    func detach() {
        if let observer { videoLayer.player?.removeTimeObserver(observer) }
        observer = nil
        videoLayer.player = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        overlay.frame = bounds
        refreshOverlay()
    }

    private func refreshOverlay() {
        guard !overlay.isHidden, let player = videoLayer.player else { return }
        overlay.videoRect = videoLayer.videoRect
        overlay.seconds = player.currentTime().seconds
        overlay.setNeedsDisplay()
    }

    private final class TrackingCanvas: UIView {
        var replay: SwingVideoReplay?
        var seconds: Double = 0
        var videoRect = CGRect.zero
        // RTMPoseBody.redshiftCOCOIndices is COCO 5...16: shoulders through ankles in L/R pairs.
        private static let segments = [(0,1), (0,2), (2,4), (1,3), (3,5), (0,6),
                                       (1,7), (6,7), (6,8), (8,10), (7,9), (9,11)]

        override func draw(_ rect: CGRect) {
            guard !videoRect.isEmpty, let frame = replay?.frame(at: seconds),
                  let ctx = UIGraphicsGetCurrentContext() else { return }
            let line = max(1.15, min(3, videoRect.height * 0.006))
            ctx.clip(to: videoRect)
            ctx.setLineWidth(line)
            ctx.setLineCap(.round)
            ctx.setShadow(offset: .zero, blur: line, color: UIColor.black.cgColor)
            func project(_ p: CGPoint) -> CGPoint {
                CGPoint(x: videoRect.minX + p.x * videoRect.width, y: videoRect.minY + p.y * videoRect.height)
            }
            func mark(_ p: CGPoint, radius: CGFloat) {
                let center = project(p)
                ctx.fillEllipse(in: CGRect(x: center.x - radius, y: center.y - radius,
                                           width: 2 * radius, height: 2 * radius))
            }
            ctx.setStrokeColor(UIColor.systemCyan.cgColor)
            for (a, b) in Self.segments {
                guard let start = frame.joints[a], let end = frame.joints[b] else { continue }
                ctx.move(to: project(start))
                ctx.addLine(to: project(end))
            }
            ctx.strokePath()
            ctx.setFillColor(UIColor.white.cgColor)
            for case let p? in frame.joints { mark(p, radius: line * 1.25) }
            if let bat = frame.bat {
                ctx.setStrokeColor(UIColor.systemOrange.cgColor)
                ctx.setFillColor(UIColor.systemOrange.cgColor)
                ctx.move(to: project(bat.knob))
                ctx.addLine(to: project(bat.tip))
                ctx.strokePath()
                mark(bat.knob, radius: line * 1.35)
                mark(bat.tip, radius: line * 1.35)
            }
        }
    }
}
