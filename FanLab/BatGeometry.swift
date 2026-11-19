import Foundation
import simd

struct BatPoint: Codable, Sendable {
    let x: Double
    let y: Double
    let confidence: Float
    var usable: Bool { confidence.isFinite && confidence >= 0.25 && x.isFinite && y.isFinite && (0...1).contains(x) && (0...1).contains(y) }
}
struct BatDetection: Codable, Sendable {
    let time: Double // Original source presentation timestamp, not stretched elapsed time.
    let tip: BatPoint?
    let knob: BatPoint?
    let confidence: Float
}
struct Bat3DFrame: Codable, Sendable {
    let time: Double // Elapsed from BatTrack.sourceTimeOrigin / motion.sourceTimeOrigin.
    var tip: SIMD3<Float>?
    var knob: SIMD3<Float>?
    var residual: Double?
    var status: String
}
struct BatCameraFit: Codable, Sendable {
    let horizontal: SIMD3<Double>
    let vertical: SIMD3<Double>
    let depth: SIMD3<Double>
    let scale: Double
    let translation: SIMD2<Double>
    let rmse: Double // Image-height units: image x is multiplied by width / height.
    let correspondenceCount: Int
    func project(_ point: SIMD3<Double>) -> SIMD2<Double> {
        SIMD2(simd_dot(horizontal, point), simd_dot(vertical, point)) * scale + translation
    }
    func unproject(_ image: SIMD2<Double>, depth depthValue: Double) -> SIMD3<Double> {
        let uv = (image - translation) / scale
        return horizontal * uv.x + vertical * uv.y + depth * depthValue
    }
}
struct BatTrack: Codable, Sendable {
    var modelID = "bat-20261109T164108Z"
    var modelWeightsSHA256 = "551e793cc59c9b8129b5be0dca139ec8f506127838cade2fde35ce441ecc35e6"
    var preprocessingVersion = "rgb-square768-gray114-v1"
    var selectionPolicy = "probability with visible-wrist association; confidence/inbounds/temporal/projection gates"
    let raw: [BatDetection]
    let frames: [Bat3DFrame]
    let length: Float?
    let fitRMSE: Double?
    let note: String
    var sourceTimeOrigin: Double = 0
    var camera: BatCameraFit? = nil
}

enum BatGeometry {
    static let maximumBodyRMSE = 0.045
    static let maximumBatRMSE = 0.025
    static let maximumGap = 0.05
    static let smoothingRadius = 0.035
    private static let indices = [7, 12, 8, 13, 9, 14, 17, 22, 18, 23, 19, 24]
    private static let names = ["left_shoulder", "right_shoulder", "left_elbow", "right_elbow", "left_wrist", "right_wrist", "left_hip", "right_hip", "left_knee", "right_knee", "left_ankle", "right_ankle"]
    private struct Match { let world: SIMD3<Double>; let image: SIMD2<Double>; let weight: Double }
    private struct Candidate {
        let index: Int
        let elapsed: Double
        let tip: SIMD2<Double>
        let knob: SIMD2<Double>
        let grip: SIMD3<Double>
        let bodyCenter: SIMD3<Double>
        let projectedLength: Double
    }

    static func reconstruct(detections: [BatDetection], pose: PoseResult, motion: ReconstructedMotion) -> BatTrack {
        var frames = detections.map { Bat3DFrame(time: $0.time - motion.sourceTimeOrigin, tip: nil, knob: nil, residual: nil, status: "Missing detection") }
        func result(_ note: String, length: Double? = nil, camera: BatCameraFit? = nil) -> BatTrack {
            BatTrack(raw: detections, frames: frames, length: length.map(Float.init), fitRMSE: camera?.rmse,
                     note: note, sourceTimeOrigin: motion.sourceTimeOrigin, camera: camera)
        }
        guard pose.displayWidth > 0, pose.displayHeight > 0, pose.displayWidth.isFinite, pose.displayHeight.isFinite,
              motion.sourceTimeOrigin.isFinite, motion.positions.count == motion.times.count * 78,
              motion.positions.allSatisfy(\.isFinite), motion.times.count >= 2,
              increasing(motion.times), increasing(detections.map(\.time)) else {
            frames = frames.map { var f = $0; f.status = "Invalid timing or geometry"; return f }
            return result("Bat unavailable: invalid source timing or body geometry.")
        }
        let aspect = pose.displayWidth / pose.displayHeight
        var matches: [Match] = [], bodyHeights: [Double] = []
        for frame in pose.frames where frame.people == 1 {
            guard let world = body(at: frame.time - motion.sourceTimeOrigin, motion: motion) else { continue }
            for joint in indices.indices {
                guard let point = frame.points[names[joint]], point.visible else { continue }
                matches.append(Match(world: world[indices[joint]], image: SIMD2(point.x * aspect, point.y), weight: Double(point.confidence)))
            }
            let leg = (simd_distance(world[17], world[18]) + simd_distance(world[18], world[19])
                       + simd_distance(world[22], world[23]) + simd_distance(world[23], world[24])) / 2
            let hips = (world[17] + world[22]) / 2
            bodyHeights.append(leg + simd_distance(hips, world[3]) + simd_distance(world[3], world[5]) * 1.5)
        }
        let fittedCamera = fit(matches)
        guard let camera = fittedCamera, camera.rmse <= maximumBodyRMSE,
              let bodyHeight = quantile(bodyHeights.filter { $0.isFinite && $0 > 0.05 }, 0.5) else {
            frames = frames.map { var f = $0; f.status = "Body camera fit rejected"; return f }
            return result("Bat unavailable: the fixed-camera body projection did not fit reliably. Keep the phone steady and the full body visible.", camera: fittedCamera)
        }
        let associationLimit = min(0.12, max(0.035, bodyHeight * camera.scale * 0.13))
        var candidates: [Candidate] = []
        for (index, detection) in detections.enumerated() {
            guard detection.confidence.isFinite, detection.confidence >= 0.25,
                  let tip = detection.tip, let knob = detection.knob, tip.usable, knob.usable else {
                frames[index].status = "Missing, low-confidence, or out-of-frame endpoints"; continue
            }
            let elapsed = detection.time - motion.sourceTimeOrigin
            guard let world = body(at: elapsed, motion: motion),
                  let observed = nearestPose(at: detection.time, pose: pose), observed.people == 1 else {
                frames[index].status = "No matching body frame"; continue
            }
            let uvTip = SIMD2(tip.x * aspect, tip.y), uvKnob = SIMD2(knob.x * aspect, knob.y)
            let wristDistances: [Double] = ["left_wrist", "right_wrist"].compactMap { name in
                guard let p = observed.points[name], p.visible else { return nil }
                return simd_distance(SIMD2(p.x * aspect, p.y), uvKnob)
            }
            guard let nearestWrist = wristDistances.min(), nearestWrist <= associationLimit else {
                frames[index].status = "Knob is not associated with a visible hand"; continue
            }
            let length = simd_distance(uvTip, uvKnob) / camera.scale
            guard length > bodyHeight * 0.06, length < bodyHeight * 0.72 else {
                frames[index].status = "Implausible projected bat length"; continue
            }
            if let previous = candidates.last, elapsed - previous.elapsed <= maximumGap {
                let dt = elapsed - previous.elapsed
                if simd_distance(uvKnob, previous.knob) > 0.04 + 3 * dt || simd_distance(uvTip, previous.tip) > 0.08 + 12 * dt {
                    frames[index].status = "Endpoint jump rejected"; continue
                }
            }
            // Visibility and nearest-wrist identity gate association only. The
            // depth anchor is always the midpoint of BOTH predicted wrists, so
            // crossing/occluding wrists cannot silently switch the 3D anchor.
            let grip = (world[9] + world[14]) / 2
            let bodyCenter = (world[17] + world[22]) / 2
            candidates.append(Candidate(index: index, elapsed: elapsed, tip: uvTip, knob: uvKnob,
                                        grip: grip, bodyCenter: bodyCenter, projectedLength: length))
        }
        guard candidates.count >= 3, let projected90 = quantile(candidates.map(\.projectedLength), 0.9) else {
            return result("Bat unavailable: fewer than three reliable tip/knob detections associated with the hitter’s hands.", camera: camera)
        }
        // The single camera cannot measure bat length or depth. A robust lower
        // bound from image lengths is combined with a normalized-body-size prior.
        let length = max(bodyHeight * 0.48, projected90 * 1.025)
        guard length <= bodyHeight * 0.70 else {
            return result("Bat unavailable: observed length is inconsistent with the body-size prior.", camera: camera)
        }
        var previousDirection: SIMD3<Double>?, previousTime: Double?
        var previousRelativeKnob: SIMD3<Double>?
        for candidate in candidates {
            guard candidate.projectedLength <= length else {
                frames[candidate.index].status = "Bat length outlier"; continue
            }
            let delta = (candidate.tip - candidate.knob) / camera.scale
            let inPlane = camera.horizontal * delta.x + camera.vertical * delta.y
            let depthAmount = sqrt(max(0, length * length - simd_length_squared(inPlane)))
            let plus = (inPlane + camera.depth * depthAmount) / length
            let minus = (inPlane - camera.depth * depthAmount) / length
            let consecutive = previousTime.map { candidate.elapsed - $0 <= maximumGap } == true
            let direction: SIMD3<Double>
            if consecutive, let previousDirection {
                direction = simd_dot(previousDirection, plus) >= simd_dot(previousDirection, minus) ? plus : minus
                let angle = acos(min(1, max(-1, simd_dot(direction, previousDirection))))
                if angle > 0.6 + 50 * (candidate.elapsed - (previousTime ?? candidate.elapsed)) {
                    frames[candidate.index].status = "3D direction jump rejected"; continue
                }
            } else {
                // Initial depth branch is a declared pose prior, not measured
                // depth: prefer an elevated tip. There are two valid projections.
                direction = plus.z >= minus.z ? plus : minus
            }
            let depth = simd_dot(camera.depth, candidate.grip)
            let knob = camera.unproject(candidate.knob, depth: depth)
            let relativeKnob = knob - candidate.bodyCenter
            if consecutive, let previousRelativeKnob, let previousTime {
                let dt = candidate.elapsed - previousTime
                let change = relativeKnob - previousRelativeKnob
                let depthChange = abs(simd_dot(camera.depth, change))
                // Reprojection cannot reveal jumps along the viewing axis.
                // Reject depth and full translation discontinuities relative to
                // the hips; do not clamp or hide them with smoothing.
                if depthChange > bodyHeight * (0.025 + 3 * dt) || simd_length(change) > bodyHeight * (0.06 + 10 * dt) {
                    frames[candidate.index].status = "Body-relative depth or translation jump rejected"; continue
                }
            }
            let tip = knob + direction * length
            let error = reprojection(tip: tip, knob: knob, observedTip: candidate.tip, observedKnob: candidate.knob, camera: camera)
            guard error <= maximumBatRMSE else { frames[candidate.index].status = "Bat reprojection rejected"; continue }
            frames[candidate.index] = Bat3DFrame(time: candidate.elapsed, tip: SIMD3<Float>(tip), knob: SIMD3<Float>(knob), residual: error, status: "Estimated depth; two-branch ambiguity")
            previousDirection = direction; previousTime = candidate.elapsed; previousRelativeKnob = relativeKnob
        }
        frames = smoothTracked(frames, length: Float(length))
        for candidate in candidates {
            guard let tip = frames[candidate.index].tip, let knob = frames[candidate.index].knob else { continue }
            let residual = reprojection(tip: SIMD3<Double>(tip), knob: SIMD3<Double>(knob), observedTip: candidate.tip, observedKnob: candidate.knob, camera: camera)
            frames[candidate.index].residual = residual
            if residual > maximumBatRMSE {
                frames[candidate.index].tip = nil; frames[candidate.index].knob = nil
                frames[candidate.index].status = "Post-smoothing reprojection rejected"
            }
        }
        return result("Estimated bat geometry from 2D endpoints, a fixed weak-perspective camera, predicted-wrist-midpoint depth anchor, and body-size length prior. Depth/length are not measured; the initial elevated-tip branch and later continuous branch remain ambiguous. Body-relative depth/translation jumps are rejected. Smoothing is applied after tracking within ±35 ms, without filling missing frames or crossing gaps over 50 ms.", length: length, camera: camera)
    }

    // Local linear regression evaluated at the original timestamp avoids the
    // phase delay of a trailing average and the timing bias of irregular samples.
    static func smoothTracked(_ frames: [Bat3DFrame], length: Float) -> [Bat3DFrame] {
        var output = frames, start = 0
        while start < frames.count {
            guard frames[start].tip != nil, frames[start].knob != nil else { start += 1; continue }
            var end = start
            while end + 1 < frames.count, frames[end + 1].tip != nil, frames[end + 1].knob != nil,
                  frames[end + 1].time - frames[end].time <= maximumGap { end += 1 }
            if end - start >= 2 {
                for index in start...end {
                    let radius = min(smoothingRadius, frames[index].time - frames[start].time, frames[end].time - frames[index].time)
                    guard radius > 0.000001 else { continue }
                    let samples = (start...end).filter { abs(frames[$0].time - frames[index].time) <= radius + 1e-9 }
                    guard samples.count >= 3 else { continue }
                    let offsets = samples.map { frames[$0].time - frames[index].time }
                    let centers = samples.map { (SIMD3<Double>(frames[$0].tip!) + SIMD3<Double>(frames[$0].knob!)) / 2 }
                    let directions = samples.map { simd_normalize(SIMD3<Double>(frames[$0].tip!) - SIMD3<Double>(frames[$0].knob!)) }
                    guard let center = intercept(offsets: offsets, values: centers, radius: radius),
                          let vector = intercept(offsets: offsets, values: directions, radius: radius), simd_length_squared(vector) > 0.25 else { continue }
                    let direction = simd_normalize(vector), half = Double(length) / 2
                    output[index].tip = SIMD3<Float>(center + direction * half)
                    output[index].knob = SIMD3<Float>(center - direction * half)
                }
            }
            start = end + 1
        }
        return output
    }
    private static func intercept(offsets: [Double], values: [SIMD3<Double>], radius: Double) -> SIMD3<Double>? {
        var s0 = 0.0, s1 = 0.0, s2 = 0.0
        var v0 = SIMD3<Double>(repeating: 0), v1 = SIMD3<Double>(repeating: 0)
        for (t, value) in zip(offsets, values) {
            let weight = max(0.05, 1 - (t / radius) * (t / radius))
            s0 += weight; s1 += weight * t; s2 += weight * t * t
            v0 += value * weight; v1 += value * (weight * t)
        }
        let denominator = s0 * s2 - s1 * s1
        return denominator > 1e-15 ? (v0 * s2 - v1 * s1) / denominator : nil
    }
    private static func fit(_ matches: [Match]) -> BatCameraFit? {
        guard matches.count >= 24 else { return nil }
        var weights = matches.map(\.weight), camera: BatCameraFit?
        for _ in 0..<3 {
            let sum = weights.reduce(0, +)
            guard sum > 0 else { return nil }
            var center = SIMD3<Double>(repeating: 0), imageCenter = SIMD2<Double>(repeating: 0)
            for (match, w) in zip(matches, weights) { center += match.world * w; imageCenter += match.image * w }
            center /= sum; imageCenter /= sum
            var covariance = simd_double3x3(columns: (.zero, .zero, .zero))
            var bx = SIMD3<Double>(repeating: 0), by = SIMD3<Double>(repeating: 0)
            for (match, w) in zip(matches, weights) {
                let p = match.world - center, q = match.image - imageCenter
                covariance += simd_double3x3(columns: (p * p.x, p * p.y, p * p.z)) * w
                bx += p * (q.x * w); by += p * (q.y * w)
            }
            let trace = covariance[0, 0] + covariance[1, 1] + covariance[2, 2]
            guard trace > 1e-8, simd_determinant(covariance) / (trace * trace * trace) > 1e-8 else { return nil }
            let inverse = simd_inverse(covariance)
            let a = inverse * bx, b = inverse * by
            guard simd_length(a) > 1e-6, simd_length(b) > 1e-6 else { return nil }
            let horizontal = simd_normalize(a)
            let perpendicular = b - horizontal * simd_dot(b, horizontal)
            guard simd_length(perpendicular) > 1e-6 else { return nil }
            let vertical = simd_normalize(perpendicular), depth = simd_normalize(simd_cross(horizontal, vertical))
            var numerator = 0.0, denominator = 0.0
            for (match, w) in zip(matches, weights) {
                let p = match.world - center, q = match.image - imageCenter
                let projected = SIMD2(simd_dot(horizontal, p), simd_dot(vertical, p))
                numerator += simd_dot(projected, q) * w; denominator += simd_length_squared(projected) * w
            }
            let scale = numerator / max(1e-15, denominator)
            guard scale.isFinite, scale > 1e-5 else { return nil }
            let translation = imageCenter - SIMD2(simd_dot(horizontal, center), simd_dot(vertical, center)) * scale
            var squaredError: Double = 0
            var totalWeight: Double = 0
            var nextWeights: [Double] = []
            nextWeights.reserveCapacity(matches.count)
            for match in matches {
                let x: Double = simd_dot(horizontal, match.world)
                let y: Double = simd_dot(vertical, match.world)
                let projected: SIMD2<Double> = SIMD2<Double>(x, y) * scale + translation
                let error: Double = simd_distance(projected, match.image)
                squaredError += error * error * match.weight
                totalWeight += match.weight
                let robustFactor: Double = min(1, 0.025 / max(1e-8, error))
                nextWeights.append(match.weight * robustFactor)
            }
            let rmse: Double = sqrt(squaredError / totalWeight)
            camera = BatCameraFit(horizontal: horizontal, vertical: vertical, depth: depth, scale: scale, translation: translation, rmse: rmse, correspondenceCount: matches.count)
            weights = nextWeights
        }
        return camera
    }
    private static func body(at time: Double, motion: ReconstructedMotion) -> [SIMD3<Double>]? {
        guard time.isFinite, let first = motion.times.first, let last = motion.times.last, time >= first - 1e-6, time <= last + 1e-6 else { return nil }
        var lower = 0, upper = motion.times.count - 1
        while upper - lower > 1 { let middle = (lower + upper) / 2; if motion.times[middle] <= time { lower = middle } else { upper = middle } }
        let fraction = min(1, max(0, (time - motion.times[lower]) / (motion.times[upper] - motion.times[lower])))
        return (0..<26).map { joint in
            let a = lower * 78 + joint * 3, b = upper * 78 + joint * 3
            let p = SIMD3<Double>(Double(motion.positions[a]), Double(motion.positions[a + 1]), Double(motion.positions[a + 2]))
            let q = SIMD3<Double>(Double(motion.positions[b]), Double(motion.positions[b + 1]), Double(motion.positions[b + 2]))
            return p + (q - p) * fraction
        }
    }
    private static func nearestPose(at time: Double, pose: PoseResult) -> PoseFrame? {
        guard let frame = pose.frames.min(by: { abs($0.time - time) < abs($1.time - time) }),
              abs(frame.time - time) <= max(0.003, 0.55 / max(1, pose.measuredFPS)) else { return nil }
        return frame
    }
    private static func reprojection(tip: SIMD3<Double>, knob: SIMD3<Double>, observedTip: SIMD2<Double>, observedKnob: SIMD2<Double>, camera: BatCameraFit) -> Double {
        sqrt((simd_length_squared(camera.project(tip) - observedTip) + simd_length_squared(camera.project(knob) - observedKnob)) / 2)
    }
    private static func increasing(_ values: [Double]) -> Bool { values.allSatisfy(\.isFinite) && zip(values, values.dropFirst()).allSatisfy { $1 > $0 } }
    private static func quantile(_ values: [Double], _ q: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted(), index = Double(values.count - 1) * q
        let lo = Int(floor(index)), hi = Int(ceil(index))
        return sorted[lo] + (sorted[hi] - sorted[lo]) * (index - Double(lo))
    }
}
