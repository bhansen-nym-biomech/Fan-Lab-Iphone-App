import Foundation
import simd

/// A Redshift trial in original-side, body-size coordinates. Each frame is knob XYZ, then tip XYZ.
struct RigidBatTrack {
    let positions: [Float]
    let length: Float

    private struct InvalidEndpoints: LocalizedError {
        var errorDescription: String? { "The reconstructed bat endpoints are invalid." }
    }

    init(positions input: [Float]) throws {
        guard !input.isEmpty, input.count.isMultiple(of: 6), input.allSatisfy(\.isFinite) else {
            throw InvalidEndpoints()
        }
        let count = input.count / 6
        var lengths = [Double]()
        lengths.reserveCapacity(count)
        var directions = [SIMD3<Float>](repeating: .zero, count: count)
        var firstDirection: SIMD3<Float>?
        for frame in 0..<count {
            let knob = SIMD3<Double>(Self.point(input, frame * 6))
            let delta = SIMD3<Double>(Self.point(input, frame * 6 + 3)) - knob
            let magnitude = simd_length(delta)
            guard magnitude > 1e-6 else { continue }
            lengths.append(magnitude)
            let direction = SIMD3<Float>(delta / magnitude)
            directions[frame] = direction
            if firstDirection == nil { firstDirection = direction }
        }

        lengths.sort()
        let median: Float
        if lengths.isEmpty {
            median = 0
        } else {
            let mid = lengths.count / 2
            median = Float((lengths[(lengths.count - 1) / 2] + lengths[mid]) * 0.5)
        }
        guard median.isFinite else { throw InvalidEndpoints() }
        var corrected = input
        var lastDirection = firstDirection ?? .zero
        for frame in 0..<count {
            if directions[frame] != .zero { lastDirection = directions[frame] }
            let start = frame * 6
            let tip = Self.point(input, start) + lastDirection * median
            guard tip.x.isFinite, tip.y.isFinite, tip.z.isFinite else { throw InvalidEndpoints() }
            corrected[start + 3] = tip.x
            corrected[start + 4] = tip.y
            corrected[start + 5] = tip.z
        }
        self.positions = corrected
        self.length = median
    }

    /// Normalize the interpolated direction as well, so between-frame scrubbing preserves length.
    func sample(low: Int, high: Int, fraction: Float) -> (knob: SIMD3<Float>, tip: SIMD3<Float>) {
        let k0 = Self.point(positions, low * 6), t0 = Self.point(positions, low * 6 + 3)
        if fraction <= 0 || low == high { return (k0, t0) }
        let k1 = Self.point(positions, high * 6), t1 = Self.point(positions, high * 6 + 3)
        if fraction >= 1 { return (k1, t1) }
        let knob = k0 + (k1 - k0) * fraction
        guard length > 0 else { return (knob, knob) }
        let d0 = t0 - k0, d1 = t1 - k1
        let delta = d0 + (d1 - d0) * fraction
        let magnitude = simd_length(delta)
        if magnitude > length * 1e-6 { return (knob, knob + delta * (length / magnitude)) }
        // Exactly antiparallel endpoints have no unique halfway direction.
        return (knob, knob + (fraction < 0.5 ? d0 : d1))
    }

    private static func point(_ values: [Float], _ i: Int) -> SIMD3<Float> {
        SIMD3(values[i], values[i + 1], values[i + 2])
    }
}
