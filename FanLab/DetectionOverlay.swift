import UIKit

/// Uses recorded detector observations at the displayed source PTS only.
/// No model interpolation, 3D reprojection, or holding across missing frames.
enum DetectionOverlay {
    struct Observation {
        let frame: PoseFrame
        let bat: BatDetection?
    }
    static func exactIndex(at time: Double, times: [Double]) -> Int? {
        guard time.isFinite, !times.isEmpty else { return nil }
        var low = 0, high = times.count
        while low < high {
            let middle = (low + high) / 2
            if times[middle] < time { low = middle + 1 } else { high = middle }
        }
        for index in [low, low - 1] where times.indices.contains(index) {
            if abs(times[index] - time) <= 0.000001 { return index }
        }
        return nil
    }
    static func observation(at sourcePTS: Double, pose: PoseResult) -> Observation? {
        guard let index = exactIndex(at: sourcePTS, times: pose.frames.map(\.time)),
              pose.frames[index].people == 1 else { return nil }
        let raw = pose.batDetections ?? []
        let bat = exactIndex(at: sourcePTS, times: raw.map(\.time)).map { raw[$0] }
        return Observation(frame: pose.frames[index], bat: bat)
    }
    static func imageRect(size: CGSize, bounds: CGRect) -> CGRect {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
              bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let width = size.width * scale, height = size.height * scale
        return CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }
    static func map(x: Double, y: Double, into rect: CGRect) -> CGPoint {
        CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
    }
}

@MainActor
final class DetectionOverlayView: UIView {
    private let bones = CAShapeLayer(), joints = CAShapeLayer(), uncertain = CAShapeLayer()
    private let batLine = CAShapeLayer(), tip = CAShapeLayer(), knob = CAShapeLayer()
    private var observation: DetectionOverlay.Observation?
    private var imageSize = CGSize.zero
    private(set) var displayedSourcePTS: Double?
    private(set) var displayedBodyPTS: Double?
    private(set) var displayedBatPTS: Double?
    private(set) var fittedImageRect = CGRect.zero
    var enabled = true { didSet { isHidden = !enabled } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        for shape in [bones, joints, uncertain, batLine, tip, knob] {
            shape.actions = ["path": NSNull(), "bounds": NSNull(), "position": NSNull()]
            layer.addSublayer(shape)
        }
        bones.strokeColor = UIColor.systemMint.cgColor; bones.fillColor = UIColor.clear.cgColor; bones.lineWidth = 1.8
        joints.fillColor = UIColor.systemMint.cgColor; uncertain.fillColor = UIColor.systemOrange.cgColor
        batLine.strokeColor = UIColor.systemYellow.cgColor; batLine.fillColor = UIColor.clear.cgColor; batLine.lineWidth = 2.5
        tip.fillColor = UIColor.systemYellow.cgColor; knob.fillColor = UIColor.systemPink.cgColor
        for shape in [tip, knob] { shape.strokeColor = UIColor.black.cgColor; shape.lineWidth = 1 }
        accessibilityIdentifier = "detectionOverlay"
        accessibilityLabel = "Recorded 2D detections: yellow bat tip, pink knob"
        isAccessibilityElement = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func present(sourcePTS: Double, imageSize: CGSize, pose: PoseResult?) {
        displayedSourcePTS = sourcePTS
        self.imageSize = imageSize
        observation = pose.flatMap { DetectionOverlay.observation(at: sourcePTS, pose: $0) }
        displayedBodyPTS = observation?.frame.time
        displayedBatPTS = observation?.bat?.time
        redraw()
    }
    override func layoutSubviews() { super.layoutSubviews(); redraw() }
    private func redraw() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for shape in [bones, joints, uncertain, batLine, tip, knob] { shape.frame = bounds; shape.path = nil }
        fittedImageRect = DetectionOverlay.imageRect(size: imageSize, bounds: bounds)
        guard fittedImageRect.width > 0, let observation else {
            accessibilityValue = "No matching single-person observation"
            return
        }
        let rect = fittedImageRect
        let lines = UIBezierPath(), dots = UIBezierPath(), low = UIBezierPath()
        for (a, b) in Skeleton.visibleBones(in: observation.frame) {
            lines.move(to: Skeleton.map(a, into: rect)); lines.addLine(to: Skeleton.map(b, into: rect))
        }
        for point in observation.frame.points.values where point.visible {
            let center = Skeleton.map(point, into: rect)
            let circle = UIBezierPath(ovalIn: CGRect(x: center.x - 2.5, y: center.y - 2.5, width: 5, height: 5))
            (point.confidence < 0.6 ? low : dots).append(circle)
        }
        bones.path = lines.cgPath; joints.path = dots.cgPath; uncertain.path = low.cgPath
        if let detection = observation.bat, detection.confidence.isFinite, detection.confidence >= 0.25 {
            func center(_ p: BatPoint?) -> CGPoint? {
                guard let p, p.usable else { return nil }
                return DetectionOverlay.map(x: p.x, y: p.y, into: rect)
            }
            let a = center(detection.tip), b = center(detection.knob)
            if let a { tip.path = UIBezierPath(ovalIn: CGRect(x: a.x - 4, y: a.y - 4, width: 8, height: 8)).cgPath }
            if let b { knob.path = UIBezierPath(ovalIn: CGRect(x: b.x - 4, y: b.y - 4, width: 8, height: 8)).cgPath }
            if let a, let b {
                let path = UIBezierPath(); path.move(to: a); path.addLine(to: b); batLine.path = path.cgPath
            }
        }
        accessibilityValue = String(format: "Source PTS %.6f; body %.6f; bat %@", displayedSourcePTS ?? 0,
                                    observation.frame.time, displayedBatPTS.map { String(format: "%.6f", $0) } ?? "missing")
    }
}
