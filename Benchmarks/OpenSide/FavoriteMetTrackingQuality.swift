import Foundation

/// Eligibility for challenge scores, using upright native observations before reconstruction.
/// The geometry and thresholds come from the scoreboard pilot. A moving hand OR barrel is
/// sufficient here: this screen rejects obvious idle takes and cannot grade swing mechanics.
enum FavoriteMetTrackingQuality {
    typealias Frame = (time: Double, joints: [CGPoint?], tip: CGPoint?)
    private static let windowSeconds = 2.9

    private enum Evidence: Int, Comparable {
        case bodyMissing, handsMissing, batMissing, stationary, swing
        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

        var reason: String? {
            switch self {
            case .bodyMissing: return "Keep your whole body in the frame and take another swing."
            case .handsMissing: return "Keep your hands visible through the swing and try again."
            case .batMissing: return "Keep the barrel in the frame and take another swing."
            case .stationary: return "Take a full swing after the countdown and follow through."
            case .swing: return nil
            }
        }
    }

    private struct Observed {
        let time: Double
        let bodyVisible: Bool
        let torso: Double?
        let hands: SIMD2<Double>?
        let tip: SIMD2<Double>?

        init(_ frame: Frame, aspect: Double) {
            time = frame.time
            func point(_ p: CGPoint?) -> SIMD2<Double>? {
                guard let p, p.x.isFinite, p.y.isFinite else { return nil }
                return SIMD2(Double(p.x) * aspect, Double(p.y))
            }
            let joints = frame.joints.map(point)
            func midpoint(_ a: Int, _ b: Int) -> SIMD2<Double>? {
                guard joints.count == 12, let x = joints[a], let y = joints[b] else { return nil }
                return (x + y) * 0.5
            }
            bodyVisible = joints.count == 12 && joints.compactMap { $0 }.count >= 8
            if let hips = midpoint(6, 7) {
                torso = midpoint(0, 1).map { hypot($0.x - hips.x, $0.y - hips.y) }
                hands = midpoint(4, 5).map { $0 - hips }
                tip = point(frame.tip).map { $0 - hips }
            } else {
                torso = nil; hands = nil; tip = nil
            }
        }
    }

    static func retakeReason(frames: [Frame], aspectRatio: Double) -> String? {
        guard frames.count >= 4, aspectRatio.isFinite, aspectRatio > 0,
              frames.allSatisfy({ $0.time.isFinite }),
              zip(frames, frames.dropFirst()).allSatisfy({ $0.time < $1.time }) else {
            return Evidence.bodyMissing.reason
        }
        let observed = frames.map { Observed($0, aspect: aspectRatio) }
        // Extended film-room clips can begin or end on a long hold. Check one contiguous
        // window at a time so a short swing is not buried in stationary frames.
        var best = Evidence.bodyMissing
        var end = 0
        for start in observed.indices {
            while end < observed.count && observed[end].time - observed[start].time <= windowSeconds {
                end += 1
            }
            best = max(best, evaluate(observed[start..<end]))
            if best == .swing || end == observed.count { break }
        }
        return best.reason
    }

    private static func percentile(_ sorted: [Double], _ q: Double) -> Double {
        let index = Double(sorted.count - 1) * q
        let lo = Int(index)
        return sorted[lo] + (index - Double(lo)) * (sorted[Int(ceil(index))] - sorted[lo])
    }

    private static func travel(_ points: [SIMD2<Double>], scale: Double) -> Double {
        let x = points.map(\.x).sorted(), y = points.map(\.y).sorted()
        return hypot(percentile(x, 0.9) - percentile(x, 0.1),
                     percentile(y, 0.9) - percentile(y, 0.1)) / scale
    }

    private static func evaluate(_ window: ArraySlice<Observed>) -> Evidence {
        let torsos = window.compactMap(\.torso).sorted()
        guard window.filter(\.bodyVisible).count * 2 >= window.count, torsos.count >= 3 else { return .bodyMissing }
        let scale = percentile(torsos, 0.5)
        guard scale > 0.01 else { return .bodyMissing }

        let wrists = window.filter { $0.hands != nil }
        guard wrists.count >= 4, let handStart = wrists.first, let handEnd = wrists.last,
              handEnd.time - handStart.time >= 0.12 else { return .handsMissing }
        let tips = window.filter { $0.tip != nil }
        guard tips.count >= 4, Double(tips.count) >= 0.08 * Double(window.count),
              let tipStart = tips.first, let tipEnd = tips.last,
              tipEnd.time - tipStart.time >= 0.12 else { return .batMissing }
        if travel(wrists.compactMap(\.hands), scale: scale) >= 0.4 ||
           travel(tips.compactMap(\.tip), scale: scale) >= 0.75 { return .swing }
        return .stationary
    }
}
