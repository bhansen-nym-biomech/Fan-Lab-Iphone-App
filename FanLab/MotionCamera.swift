import simd
import Foundation

struct MotionCameraState: Equatable {
    var yaw: Float = 0.65
    var pitch: Float = 0.12
    var zoom: Float = 1

    mutating func orbit(horizontal: Float, vertical: Float) {
        yaw -= horizontal * 0.008
        pitch = min(1.25, max(-0.05, pitch + vertical * 0.006))
    }
    mutating func setZoom(_ value: Float) { zoom = min(3, max(0.35, value)) }

    func transform(target: SIMD3<Float>, radius: Float, aspect: Float) -> simd_float4x4 {
        let halfVertical: Float = 22 * .pi / 180
        let halfHorizontal = atan(tan(halfVertical) * max(0.01, aspect))
        let distance = radius / sin(min(halfVertical, halfHorizontal)) * 1.22 * zoom
        let backward = SIMD3(sin(yaw) * cos(pitch), sin(pitch), cos(yaw) * cos(pitch))
        let right = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), backward))
        let up = simd_cross(backward, right)
        let position = target + backward * distance
        return simd_float4x4(columns: (SIMD4(right, 0), SIMD4(up, 0), SIMD4(backward, 0), SIMD4(position, 1)))
    }
}

enum MotionCamera {
    // A deterministic visual center for the whole clip, not a measured center
    // of mass. Using the trunk keeps moving hands from pulling the orbit target.
    static func bodyCenter(_ motion: ReconstructedMotion) -> SIMD3<Float> {
        var total = SIMD3<Float>(repeating: 0), count: Float = 0
        guard motion.positions.count == motion.times.count * 78 else { return .zero }
        for frame in motion.times.indices {
            let offset = frame * 78
            let hips = MotionSkeleton.scenePoint(SIMD3(motion.positions[offset], motion.positions[offset + 1], motion.positions[offset + 2]))
            let neck = MotionSkeleton.scenePoint(SIMD3(motion.positions[offset + 9], motion.positions[offset + 10], motion.positions[offset + 11]))
            let center = hips * 0.65 + neck * 0.35
            if center.x.isFinite && center.y.isFinite && center.z.isFinite { total += center; count += 1 }
        }
        return count > 0 ? total / count : .zero
    }
}

enum MotionVisualStyle: String, CaseIterable {
    case skeleton = "KinaTrax"
    case joints = "Joints"
}
