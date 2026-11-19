import SceneKit
import UIKit
import simd

@MainActor
final class BatScene {
    let root = SCNNode()
    private let bat = SCNNode()
    private let knobNode = SCNNode()
    private let track: BatTrack
    private let interpolate: Bool
    private let times: [Double]
    init(track: BatTrack, bodyHeight: Float, interpolate: Bool = false) {
        self.track = track
        self.interpolate = interpolate
        self.times = track.frames.map(\.time)
        root.name = "estimatedBatTrack"
        let length = CGFloat(track.length ?? 0)
        let wood = SCNMaterial()
        wood.diffuse.contents = UIColor(red: 0.95, green: 0.66, blue: 0.29, alpha: 1)
        wood.lightingModel = .blinn; wood.shininess = 0.3
        let shaft = SCNCone(topRadius: CGFloat(bodyHeight * 0.013), bottomRadius: CGFloat(bodyHeight * 0.004), height: length)
        shaft.radialSegmentCount = 16; shaft.firstMaterial = wood
        bat.geometry = shaft
        let knobGeometry = SCNCylinder(radius: CGFloat(bodyHeight * 0.009), height: CGFloat(bodyHeight * 0.006))
        knobGeometry.firstMaterial = wood
        knobNode.geometry = knobGeometry; knobNode.position.y = -Float(length) / 2
        bat.addChildNode(knobNode); root.addChildNode(bat); bat.isHidden = true
        let trailMaterial = SCNMaterial()
        trailMaterial.diffuse.contents = UIColor(red: 0.95, green: 0.66, blue: 0.29, alpha: 0.24)
        trailMaterial.lightingModel = .constant
        var vertices: [SCNVector3] = [], indices: [Int32] = []
        for index in 1..<max(1, track.frames.count) {
            let a = track.frames[index - 1], b = track.frames[index]
            guard b.time - a.time <= BatGeometry.maximumGap, let p = a.tip, let q = b.tip else { continue }
            let start = Int32(vertices.count)
            let from = MotionSkeleton.scenePoint(p), to = MotionSkeleton.scenePoint(q)
            vertices.append(SCNVector3(from.x, from.y, from.z)); vertices.append(SCNVector3(to.x, to.y, to.z))
            indices += [start, start + 1]
        }
        if !vertices.isEmpty {
            let path = SCNGeometry(sources: [SCNGeometrySource(vertices: vertices)], elements: [SCNGeometryElement(indices: indices, primitiveType: .line)])
            path.firstMaterial = trailMaterial
            root.addChildNode(SCNNode(geometry: path))
        }
    }
    func render(at time: Double) {
        if interpolate {
            guard let pair = MotionSkeleton.framePair(at: time, times: times),
                  let aTip = track.frames[pair.lower].tip, let bTip = track.frames[pair.upper].tip,
                  let aKnob = track.frames[pair.lower].knob, let bKnob = track.frames[pair.upper].knob else {
                bat.isHidden = true; return
            }
            present(tip: aTip + (bTip-aTip)*pair.fraction, knob: aKnob + (bKnob-aKnob)*pair.fraction)
            return
        }
        var low = 0, high = track.frames.count
        while low < high {
            let mid = (low + high) / 2
            if track.frames[mid].time <= time + 0.00001 { low = mid + 1 } else { high = mid }
        }
        guard low > 0 else { bat.isHidden = true; return }
        let frame = track.frames[low - 1]
        guard time - frame.time <= BatGeometry.maximumGap, let rawTip = frame.tip, let rawKnob = frame.knob else { bat.isHidden = true; return }
        present(tip: rawTip, knob: rawKnob)
    }
    private func present(tip rawTip: SIMD3<Float>, knob rawKnob: SIMD3<Float>) {
        let tip = MotionSkeleton.scenePoint(rawTip), knob = MotionSkeleton.scenePoint(rawKnob)
        let delta = tip - knob, length = simd_length(delta)
        guard length.isFinite, length > 0.00001 else { bat.isHidden = true; return }
        bat.isHidden = false
        (bat.geometry as? SCNCone)?.height = CGFloat(length)
        knobNode.position.y = -length / 2
        bat.simdPosition = (tip + knob) / 2
        bat.simdOrientation = simd_quatf(from: SIMD3(0, 1, 0), to: delta / length)
    }
}
