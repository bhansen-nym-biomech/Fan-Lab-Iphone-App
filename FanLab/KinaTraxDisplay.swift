import SceneKit
import simd
import UIKit

/// Native port of the existing KinaTrax renderer's 18 mesh placement rules.
/// Raw network bases remain unchanged. The named Euler conversion below is the
/// existing renderer's display convention, not a claim of measured rotations.
enum KinaTraxDisplayPose {
    struct Sizing {
        // Median torso + mean leg-chain span of 14 native CBMA clips from
        // five athletes. This is a visual reference, not recovered stature.
        static let referenceBodySpan: Float = 1.4470078
        let bodySpan: Float
        var fixedPartFactor: Float { bodySpan / Self.referenceBodySpan }
        var hipsNoiseFloor: Float { bodySpan * 0.01 }
    }

    static func sizing(positions: [Float]) -> Sizing? {
        guard !positions.isEmpty, positions.count.isMultiple(of: 78) else { return nil }
        var spans: [Float] = []
        for offset in stride(from: 0, to: positions.count, by: 78) {
            func point(_ joint: Int) -> SIMD3<Float> {
                let i = offset + joint * 3
                return SIMD3(positions[i], positions[i + 1], positions[i + 2])
            }
            let shoulders = (point(7) + point(12)) / 2
            let hips = (point(17) + point(22)) / 2
            let legs = (simd_distance(point(17), point(18)) + simd_distance(point(18), point(19))
                      + simd_distance(point(22), point(23)) + simd_distance(point(23), point(24))) / 2
            let span = simd_distance(shoulders, hips) + legs
            if span.isFinite, span > 0.000001 { spans.append(span) }
        }
        guard !spans.isEmpty else { return nil }
        spans.sort()
        let middle = spans.count / 2
        let median = spans.count.isMultiple(of: 2) ? (spans[middle - 1] + spans[middle]) / 2 : spans[middle]
        return Sizing(bodySpan: median)
    }

    struct Part {
        let mesh: String
        let joint: Int
        let distal: Int
        let scale: Float
        let weight: Float
        let fixedScale: Bool
    }
    static let parts: [Part] = [
        .init(mesh: "LeftShin", joint: 18, distal: 19, scale: 1.5, weight: 0.5, fixedScale: false),
        .init(mesh: "RightShin2", joint: 23, distal: 24, scale: 1.5, weight: 0.5, fixedScale: false),
        .init(mesh: "RightThigh", joint: 22, distal: 23, scale: 1.65, weight: 0.5, fixedScale: false),
        .init(mesh: "LeftThigh", joint: 17, distal: 18, scale: 1.65, weight: 0.5, fixedScale: false),
        .init(mesh: "Spine", joint: 2, distal: 3, scale: 0.85, weight: 0.7, fixedScale: false),
        .init(mesh: "RightForeArm", joint: 13, distal: 14, scale: 0.95, weight: 0.5, fixedScale: false),
        .init(mesh: "LeftForeArm", joint: 8, distal: 9, scale: 0.95, weight: 0.5, fixedScale: false),
        .init(mesh: "RightUpperArm", joint: 12, distal: 13, scale: 1.15, weight: 0.5, fixedScale: false),
        .init(mesh: "LeftUpperArm", joint: 7, distal: 8, scale: 1.15, weight: 0.5, fixedScale: false),
        .init(mesh: "RightWrist", joint: 14, distal: 15, scale: 0.35, weight: 0.5, fixedScale: false),
        .init(mesh: "LeftWrist", joint: 9, distal: 10, scale: 0.35, weight: 0.5, fixedScale: false),
        .init(mesh: "Head", joint: 5, distal: 3, scale: 0.55, weight: 0.5, fixedScale: false),
        .init(mesh: "RightAnkle", joint: 24, distal: 25, scale: 0.7, weight: 0.5, fixedScale: false),
        .init(mesh: "LeftAnkle", joint: 19, distal: 20, scale: 0.7, weight: 0.5, fixedScale: false),
        .init(mesh: "JointSpine", joint: 1, distal: 2, scale: 0.13, weight: 0.5, fixedScale: true),
        .init(mesh: "Hips", joint: 0, distal: 1, scale: 0.13, weight: 0.3, fixedScale: true),
        .init(mesh: "JointLeftThigh", joint: 16, distal: 17, scale: 0.11, weight: 0.3, fixedScale: true),
        .init(mesh: "JointRightThigh", joint: 21, distal: 22, scale: 0.11, weight: 0.5, fixedScale: true)
    ]
    static let hiddenSourceMeshes = ["JointHead", "JointLeftUpperArm", "JointRightUpperArm", "Neck", "LeftFoot", "RightFoot2", "LeftHand", "RightHand"]
    static let fieldToScene = simd_float3x3(columns: (SIMD3(1, 0, 0), SIMD3(0, 0, -1), SIMD3(0, 1, 0)))

    /// Exact THREE.Euler.setFromRotationMatrix(..., "XYZ") display reduction.
    /// This is explicitly neither a direct matrix-to-quaternion cast nor an
    /// orthogonalization of saved coefficients. Its visual output is tested
    /// against independent Three.js fixtures from the real phone prediction.
    static func sourceDisplayRotation(_ raw: [Float]) -> simd_float3x3? {
        guard raw.count == 9, raw.allSatisfy(\.isFinite), raw.reduce(Float(0), { $0 + $1 * $1 }) > 0.000001 else { return nil }
        let y = asin(min(1, max(-1, raw[2])))
        let x: Float, z: Float
        if abs(raw[2]) < 0.9999999 {
            x = atan2(-raw[5], raw[8]); z = atan2(-raw[1], raw[0])
        } else { x = atan2(raw[7], raw[4]); z = 0 }
        return simd_float3x3(simd_quatf(angle: x, axis: SIMD3(1, 0, 0))
                            * simd_quatf(angle: y, axis: SIMD3(0, 1, 0))
                            * simd_quatf(angle: z, axis: SIMD3(0, 0, 1)))
    }

    /// Minimal swing of a display rotation to agree with its predicted joint
    /// endpoints. This does not change the raw basis or infer a new twist.
    static func alignLongitudinalAxis(_ rotation: simd_float3x3, localAxis: SIMD3<Float>, direction: SIMD3<Float>, minimumCorrectionAngle: Float = 0) -> simd_float3x3? {
        func finite(_ v: SIMD3<Float>) -> Bool { v.x.isFinite && v.y.isFinite && v.z.isFinite }
        guard finite(localAxis), finite(direction),
              finite(rotation.columns.0), finite(rotation.columns.1), finite(rotation.columns.2),
              simd_length_squared(localAxis) > 0.000000000001,
              simd_length_squared(direction) > 0.000000000001 else { return nil }
        let source = rotation * simd_normalize(localAxis)
        guard finite(source), simd_length_squared(source) > 0.000000000001 else { return nil }
        let from = simd_normalize(source), to = simd_normalize(direction)
        let cross = simd_cross(from, to), sine = simd_length(cross)
        let cosine = min(1, max(-1, simd_dot(from, to)))
        if atan2(sine, cosine) <= minimumCorrectionAngle { return rotation }
        let correction: simd_quatf
        if sine > 0.0000001 {
            correction = simd_quatf(angle: atan2(sine, cosine), axis: cross / sine)
        } else if cosine >= 0 { return rotation }
        else {
            // The 180-degree swing has no unique axis. Preserve a transverse
            // source-display axis deterministically instead of choosing a
            // frame-dependent world axis that could create a twist flip.
            var transverse = rotation.columns.0 - from * simd_dot(rotation.columns.0, from)
            if simd_length_squared(transverse) < 0.00000001 {
                transverse = rotation.columns.1 - from * simd_dot(rotation.columns.1, from)
            }
            guard simd_length_squared(transverse) > 0.000000000001 else { return nil }
            correction = simd_quatf(angle: .pi, axis: simd_normalize(transverse))
        }
        return simd_float3x3(correction) * rotation
    }
    static func longitudinalAxis(mesh: String) -> SIMD3<Float>? {
        switch mesh {
        case "Spine", "LeftForeArm", "RightForeArm": return SIMD3(0, 0, 1)
        case "LeftUpperArm", "RightUpperArm", "LeftThigh", "RightThigh", "LeftShin", "RightShin2":
            // Calibrated in local mesh coordinates from 14 native CBMA clips.
            return SIMD3(0, -0.087155743, 0.996194698)
        default: return nil
        }
    }
    static func transform(part: Part, points: [SIMD3<Float>], basis: [Float], sizing: Sizing? = nil, alignInferredBones: Bool = false) -> simd_float4x4? {
        guard points.count == 26, let rotation = sourceDisplayRotation(basis) else { return nil }
        let a = points[part.joint], b = points[part.distal]
        let length = simd_distance(a, b)
        guard length.isFinite, length > 0.000001 else { return nil }
        // Source Hips/JointSpine translations coincide. A small prediction
        // discrepancy must not switch on a whole fixed-size central mesh.
        if part.mesh == "Hips", let sizing, length <= sizing.hipsNoiseFloor { return nil }
        // nil explicitly retains the native source-coordinate convention for
        // source parity checks. Production supplies one clip-wide sizing.
        let scale = part.fixedScale ? part.scale * (sizing?.fixedPartFactor ?? 1) : length / (part.scale * 2)
        // Points are already in SceneKit coordinates. Only the world side of
        // the mesh orientation is converted; local mesh axes stay untouched.
        var r = fieldToScene * rotation
        if alignInferredBones, let axis = longitudinalAxis(mesh: part.mesh) {
            // Native bases agree within 0.1 degree; leave those poses exactly
            // alone. Correct only display swing introduced by inconsistent
            // inferred bases, keeping the source-derived twist and mesh axes.
            guard let aligned = alignLongitudinalAxis(r, localAxis: axis, direction: b - a, minimumCorrectionAngle: .pi / 1800) else { return nil }
            r = aligned
        }
        let position = a * part.weight + b * (1 - part.weight)
        return simd_float4x4(columns: (SIMD4(r.columns.0 * scale, 0), SIMD4(r.columns.1 * scale, 0),
                                      SIMD4(r.columns.2 * scale, 0), SIMD4(position, 1)))
    }
}

@MainActor
final class KinaTraxDisplay {
    let root = SCNNode()
    private var nodes: [(KinaTraxDisplayPose.Part, SCNNode)] = []
    private var sizing: KinaTraxDisplayPose.Sizing?
    private struct Span: Decodable { let offset: Int; let byteLength: Int }
    private struct Mesh: Decodable {
        let name: String; let vertexCount: Int; let indexCount: Int
        let positions: Span; let normals: Span; let indices: Span
    }
    private struct Manifest: Decodable { let sourceSHA256: String; let meshes: [Mesh] }
    private static var cache: [String: SCNGeometry]?
    static func geometries() throws -> [String: SCNGeometry] {
        if let cache { return cache }
        guard let manifestURL = Bundle.main.url(forResource: "KinaTraxDisplay", withExtension: "json"),
              let dataURL = Bundle.main.url(forResource: "KinaTraxDisplay", withExtension: "bin") else { throw CocoaError(.fileNoSuchFile) }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL))
        guard manifest.sourceSHA256 == "66ae29e7f9538b5c0ab62eff59d051272690953f848d4012f2f195dd2048cc65" else { throw CocoaError(.fileReadCorruptFile) }
        let data = try Data(contentsOf: dataURL)
        func chunk(_ span: Span) throws -> Data {
            guard span.offset >= 0, span.byteLength >= 0, span.offset + span.byteLength <= data.count else { throw CocoaError(.fileReadCorruptFile) }
            return data.subdata(in: span.offset ..< span.offset + span.byteLength)
        }
        var result: [String: SCNGeometry] = [:]
        for mesh in manifest.meshes where KinaTraxDisplayPose.parts.contains(where: { $0.mesh == mesh.name }) {
            let vertices = SCNGeometrySource(data: try chunk(mesh.positions), semantic: .vertex, vectorCount: mesh.vertexCount,
                usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
            let normals = SCNGeometrySource(data: try chunk(mesh.normals), semantic: .normal, vectorCount: mesh.vertexCount,
                usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
            let faces = SCNGeometryElement(data: try chunk(mesh.indices), primitiveType: .triangles,
                                           primitiveCount: mesh.indexCount / 3, bytesPerIndex: 4)
            let geometry = SCNGeometry(sources: [vertices, normals], elements: [faces])
            let material = SCNMaterial()
            material.diffuse.contents = UIColor(red: 0.72, green: 0.69, blue: 0.61, alpha: 1)
            material.lightingModel = .physicallyBased; material.roughness.contents = 0.62; material.metalness.contents = 0
            geometry.materials = [material]; result[mesh.name] = geometry
        }
        guard result.count == KinaTraxDisplayPose.parts.count else { throw CocoaError(.fileReadCorruptFile) }
        cache = result
        return result
    }
    init() throws {
        let geometries = try Self.geometries()
        root.name = "KinaTrax source meshes"
        for part in KinaTraxDisplayPose.parts {
            let node = SCNNode(geometry: geometries[part.mesh]); node.name = part.mesh
            root.addChildNode(node); nodes.append((part, node))
        }
    }
    func update(at time: Double, points: [SIMD3<Float>], motion: ReconstructedMotion) {
        if sizing == nil { sizing = KinaTraxDisplayPose.sizing(positions: motion.positions) }
        guard motion.bases.count == motion.times.count * 234,
              let sizing,
              let pair = MotionSkeleton.framePair(at: time, times: motion.times) else { nodes.forEach { $0.1.isHidden = true }; return }
        for (part, node) in nodes {
            let a = pair.lower * 234 + part.joint * 9, b = pair.upper * 234 + part.joint * 9
            let raw = (0..<9).map { motion.bases[a + $0] + (motion.bases[b + $0] - motion.bases[a + $0]) * pair.fraction }
            guard let transform = KinaTraxDisplayPose.transform(part: part, points: points, basis: raw, sizing: sizing, alignInferredBones: true) else { node.isHidden = true; continue }
            node.simdTransform = transform; node.isHidden = false
        }
    }
}
