import Foundation
import ImageIO
import SceneKit
import simd

/// P17's original bone hierarchy and skinning data with the batting retarget
/// calibration from Skyline's Motion Builder. All targets arrive in scene space.
final class MetsManRig {
    typealias V = SIMD3<Float>
    typealias Q = simd_quatf
    private struct Path: Decodable {
        struct Anchor: Decodable { let jointNames: [String] }
        let anchors: [Anchor]
        let startFraction, endFraction: Float
    }
    private struct Binding: Decodable {
        let boneName, distalBoneName, jointName, distalJointName, orientationSource: String
        let rotationOffset: [Float]
        let positionPath: Path?
    }
    private struct Rotation: Decodable {
        struct Position: Decodable {
            let proximalJointName: String
            let positionWeight, referenceScaleSegment: Float
            let referenceLocalCenter, targetLocalCenterOffset: [Float]
        }
        let boneName, jointName: String
        let rotationOffset: [Float]
        let positionBinding: Position?
    }
    private struct Manifest: Decodable {
        struct Retarget: Decodable { let boneBindings: [Binding]; let rotationBindings: [Rotation] }
        struct Corrections: Decodable {
            let characterRootOffsetMeters: Float?
            let upperTorsoOffsetMeters, battingRightHandAxialRollDegrees: Float?
            let shoulderSpanScale, handUniformScale, rightHandAxialRollDegrees: Float
            let leftFootFlexionOffsetDegrees, rightFootFlexionOffsetDegrees: Float
            let headLocalTranslationMeters, neckLocalTranslationMeters: [Float]?
            let headHorizontalNeckPullMeters: Float?
            let rigidHandBindings, ankleOnlyFootBindings: [Binding]
        }
        let boneMappings: [String:String]
        let retarget: Retarget
        let characterCorrection: Corrections
    }
    private struct Prepared {
        let src: Binding
        let bone: SCNNode
        let axis: V
        let fraction: Float
        let offset: Q
        let flipsRoll: Bool
    }

    static let names = ["Hips","JointSpine","Spine","Neck","JointHead","Head",
        "JointLeftUpperArm","LeftUpperArm","LeftForearm","LeftWrist","LeftHand",
        "JointRightUpperArm","RightUpperArm","RightForearm","RightWrist","RightHand",
        "JointLeftThigh","LeftThigh","LeftShin","LeftAnkle","LeftFoot",
        "JointRightThigh","RightThigh","RightShin","RightAnkle","RightFoot"]
    private static let indices = Dictionary(uniqueKeysWithValues: names.enumerated().map { ($0.element, $0.offset) })
    private let manifest: Manifest
    let root = SCNNode()
    private let bones: [String:SCNNode]
    private let bindings, feet, hands: [Prepared]
    private let restHips: V
    private let trialScale: Float
    private let baselinePoints: [V], baselineRotations: [Q]

    init(motion: BenchmarkMotion) throws {
        guard let url = Bundle.main.url(forResource: "MetsMan", withExtension: "scn", subdirectory: "ReplayRigs"),
              let config = Bundle.main.url(forResource: "MetsMan.rig", withExtension: "json", subdirectory: "ReplayRigs")
        else { throw CocoaError(.fileNoSuchFile) }
        manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: config))
        let archive = try SCNScene(url: url, options: [.checkConsistency: true])
        for node in archive.rootNode.childNodes { root.addChildNode(node) }
        func texture(_ name: String, _ extensionName: String) -> CGImage? {
            Bundle.main.url(forResource: name, withExtension: extensionName, subdirectory: "ReplayRigs")
                .flatMap { CGImageSourceCreateWithURL($0 as CFURL, nil) }
                .flatMap { source in CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 1024,
            ] as CFDictionary) }
        }
        let suit = texture("MetsManSuitAlbedo", "png"), shell = texture("MetsManShellAlbedo", "png")
        let weave = texture("MetsManSuitNormal", "jpg")
        var found: [String:SCNNode] = [:]
        var textured = Set<ObjectIdentifier>()
        root.enumerateChildNodes { node, _ in
            guard let name = node.name else { return }
            found[name] = node
            for material in (node.skinner?.baseGeometry ?? node.geometry)?.materials ?? [] where textured.insert(ObjectIdentifier(material)).inserted {
                switch material.name {
                case "mobu_metal_mat": if let shell { material.diffuse.contents = shell }
                case "mobu_blueExport_mat":
                    if let suit { material.diffuse.contents = suit }
                    if let weave { material.normal.contents = weave; material.normal.intensity = 0.30 }
                default: break
                }
            }
        }
        bones = found
        guard let hips = found["Hips"] else { throw CocoaError(.fileReadCorruptFile) }
        restHips = hips.simdWorldPosition
        func prepare(_ rows: [Binding]) throws -> [Prepared] {
            var length: [String:Float] = [:], totals: [String:Float] = [:], progress: [String:Float] = [:]
            for r in rows {
                guard let a = found[r.boneName], let b = found[r.distalBoneName], r.rotationOffset.count == 4,
                      Self.indices[r.jointName] != nil, Self.indices[r.distalJointName] != nil else { throw CocoaError(.fileReadCorruptFile) }
                let distance = simd_distance(a.simdWorldPosition, b.simdWorldPosition)
                length[r.boneName] = distance
                totals[r.jointName + r.distalJointName, default: 0] += distance
            }
            return rows.map { r in
                let a = found[r.boneName]!, b = found[r.distalBoneName]!, key = r.jointName + r.distalJointName
                let axis = Self.unit(a.simdWorldOrientation.inverse.act(b.simdWorldPosition - a.simdWorldPosition)) ?? V(0,1,0)
                let fraction = progress[key, default: 0] / max(1e-7, totals[key]!)
                progress[key, default: 0] += length[r.boneName]!
                return Prepared(src: r, bone: a, axis: axis, fraction: fraction, offset: Self.quat(r.rotationOffset),
                    flipsRoll: r.boneName.hasPrefix("Right"))
            }
        }
        bindings = try prepare(manifest.retarget.boneBindings).sorted { Self.depth($0.bone) < Self.depth($1.bone) }
        feet = try prepare(manifest.characterCorrection.ankleOnlyFootBindings)
        hands = try prepare(manifest.characterCorrection.rigidHandBindings).filter { $0.src.boneName == "LeftHand" || $0.src.boneName == "RightHand" }
        baselinePoints = stride(from: 0, to: 78, by: 3).map { i in
            V(motion.positions[i], motion.positions[i+2], -motion.positions[i+1])
        }
        baselineRotations = (0..<26).map { Self.rotation(motion, low:0, high:0, fraction:0, joint:$0) }
        var ratios: [Float] = []
        for (a,b) in [(0,2),(2,3),(3,5),(7,8),(8,9),(9,10),(12,13),(13,14),(14,15),(17,18),(18,19),(22,23),(23,24)] {
            guard let an = manifest.boneMappings[Self.names[a]], let bn = manifest.boneMappings[Self.names[b]],
                  let aa = found[an], let bb = found[bn] else { continue }
            let bind = simd_distance(aa.simdWorldPosition,bb.simdWorldPosition)
            if bind > 1e-6 { ratios.append(simd_distance(baselinePoints[a],baselinePoints[b])/bind) }
        }
        ratios.sort()
        guard !ratios.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        trialScale = (ratios[ratios.count/2]+ratios[(ratios.count-1)/2])/2
        root.simdScale = V(repeating: trialScale)
    }

    private static func depth(_ n: SCNNode) -> Int { n.parent.map { 1+depth($0) } ?? 0 }
    private static func unit(_ v: V) -> V? { simd_length_squared(v) > 1e-12 ? simd_normalize(v) : nil }
    private static func quat(_ a: [Float]) -> Q { Q(vector: SIMD4(a[0],a[1],a[2],a[3])).normalized }
    private static func vec(_ a: [Float]) -> V { V(a[0],a[1],a[2]) }

    /// CBMA provides row-major world basis coefficients. Project to the calibrated
    /// display rotation before mapping from Z-up field to Y-up SceneKit coordinates.
    private static func rotation(_ motion: BenchmarkMotion, low: Int, high: Int, fraction: Float, joint: Int) -> Q {
        let a = low*234+joint*9, b = high*234+joint*9
        let raw = (0..<9).map { motion.bases[a+$0]+(motion.bases[b+$0]-motion.bases[a+$0])*fraction }
        let field = simd_float3x3(columns: (V(raw[0],raw[3],raw[6]), V(raw[1],raw[4],raw[7]), V(raw[2],raw[5],raw[8])))
        let q = Q(KinaTraxDisplayPose.fieldToScene * field)
        return simd_length_squared(q.vector) > 1e-8 ? q.normalized : Q(angle: 0, axis: V(0,1,0))
    }
    private static func frame(_ direction: V, _ side: V) -> Q? {
        guard let primary = unit(direction), let lateral = unit(side - primary*simd_dot(primary,side)) else { return nil }
        return Q(simd_float3x3(columns: (primary,simd_cross(lateral,primary),lateral))).normalized
    }
    private func landmarkFrame(_ points: [V], _ source: String, _ joint: Int) -> Q? {
        let left = source.hasPrefix("left")
        switch source {
        case "pelvisLandmarks": return Self.frame(points[2]-points[0], points[22]-points[17])
        case "torsoLandmarks": return Self.frame(points[3]-points[2], points[12]-points[7])
        case "headLandmarks": return Self.frame(points[5]-points[3], points[12]-points[7])
        case "leftLegLandmarks", "rightLegLandmarks": return Self.frame(points[joint+1]-points[joint], points[22]-points[17])
        case "leftArmLandmarks", "rightArmLandmarks", "leftHandLandmarks", "rightHandLandmarks":
            let s = left ? 7 : 12
            if joint == s { return Self.frame(points[s+1]-points[s], points[s+2]-points[s]) }
            return Self.frame(points[s+2]-points[s+1], points[s]-points[s+1])
        default: return nil
        }
    }
    private func positions(_ r: Binding, _ points: [V]) -> (V,V) {
        guard let path = r.positionPath else { return (points[Self.indices[r.jointName]!], points[Self.indices[r.distalJointName]!]) }
        let anchors = path.anchors.map { a in a.jointNames.reduce(V.zero) { $0+points[Self.indices[$1]!] }/Float(a.jointNames.count) }
        let lengths = zip(anchors, anchors.dropFirst()).map { simd_distance($0,$1) }
        func along(_ fraction: Float) -> V {
            var remaining = fraction*lengths.reduce(0,+)
            for i in lengths.indices where lengths[i] > 1e-8 {
                if remaining <= lengths[i] { return anchors[i]+(anchors[i+1]-anchors[i])*(remaining/lengths[i]) }
                remaining -= lengths[i]
            }
            return anchors.last!
        }
        return (along(path.startFraction), along(path.endFraction))
    }
    private func rotation(_ binding: Prepared, _ source: Q, _ direction: V) -> Q {
        var q = (source*binding.offset).normalized
        if let d = Self.unit(direction) {
            q = (Q(from: q.act(binding.axis), to:d)*q).normalized
            if binding.flipsRoll { q = Q(angle: .pi,axis:d)*q }
        }
        return q
    }
    func update(points: [V], motion: BenchmarkMotion, low: Int, high: Int, fraction: Float, rightHanded: Bool) {
        let c = manifest.characterCorrection
        var p = points
        let spine = Self.unit(p[2]-p[0]) ?? V(0,1,0)
        p[0] += spine*(c.characterRootOffsetMeters ?? 0.07)
        let middle = (p[7]+p[12])/2, half = (p[12]-p[7])*(c.shoulderSpanScale/2)
        p[7] = middle-half; p[12] = middle+half
        for i in [2,3,7,12] { p[i] += spine*(c.upperTorsoOffsetMeters ?? 0) }
        root.simdPosition = p[0]-restHips*trialScale
        for b in bindings {
            let (a,z) = positions(b.src,p), idx = Self.indices[b.src.jointName]!
            let q = landmarkFrame(p,b.src.orientationSource,idx) ?? Self.rotation(motion,low:low,high:high,fraction:fraction,joint:idx)
            b.bone.simdWorldPosition = a+(z-a)*b.fraction
            b.bone.simdWorldOrientation = rotation(b,q,z-a)
        }
        for b in feet+hands {
            let i = Self.indices[b.src.jointName]!, isFoot = b.src.boneName.hasSuffix("Foot")
            let d = p[i+1]-p[i]
            guard let base = landmarkFrame(baselinePoints,b.src.orientationSource,i) else { continue }
            let raw = Self.rotation(motion,low:low,high:high,fraction:fraction,joint:i)
            let sideAxis = (raw*baselineRotations[i].inverse*base).act(V(0,0,1))
            guard let o = Self.frame(d,sideAxis) ?? landmarkFrame(p,b.src.orientationSource,i) else { continue }
            var q = rotation(b,o,d)
            if isFoot {
                let degrees = b.src.boneName == "LeftFoot" ? c.leftFootFlexionOffsetDegrees : c.rightFootFlexionOffsetDegrees
                q = Q(angle: degrees * .pi/180,axis:o.act(V(0,0,1)))*q
            } else {
                b.bone.simdScale = V(repeating: c.handUniformScale)
                if b.src.boneName == "RightHand", let axis = Self.unit(d) {
                    let degrees = rightHanded ? (c.battingRightHandAxialRollDegrees ?? c.rightHandAxialRollDegrees) : c.rightHandAxialRollDegrees
                    q = Q(angle:degrees * .pi/180,axis:axis)*q
                }
            }
            b.bone.simdWorldPosition = p[i]; b.bone.simdWorldOrientation = q
        }
        for r in manifest.retarget.rotationBindings {
            guard let bone=bones[r.boneName], let i=Self.indices[r.jointName], r.rotationOffset.count==4 else { continue }
            let raw = Self.rotation(motion,low:low,high:high,fraction:fraction,joint:i)
            var q = (raw*Self.quat(r.rotationOffset)).normalized, target = p[i]
            if let pb = r.positionBinding, let j = Self.indices[pb.proximalJointName] {
                if let axis = Self.unit(p[i]-p[j]) { q = Q(angle:285 * .pi/180, axis:axis)*q }
                if let neck = bones["Neck"], let shift = c.neckLocalTranslationMeters { neck.simdWorldPosition += q.act(Self.vec(shift)) }
                let scale = simd_distance(p[i],p[j])/(pb.referenceScaleSegment*2)
                target = p[j]+(p[i]-p[j])*pb.positionWeight + raw.act(Self.vec(pb.referenceLocalCenter)*scale)
                        - q.act(Self.vec(pb.targetLocalCenterOffset)*trialScale)
            }
            if let shift = c.headLocalTranslationMeters { target += q.act(Self.vec(shift)) }
            if let neck = bones["Neck"], let maxPull = c.headHorizontalNeckPullMeters {
                var d = neck.simdWorldPosition-target; d.y = 0
                if let axis = Self.unit(d) { target += axis*min(simd_length(d),maxPull) }
            }
            bone.simdWorldOrientation = q; bone.simdWorldPosition = target
        }
    }
}
