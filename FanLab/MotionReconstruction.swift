import Foundation
import CoreML

enum BattingSide: String, Codable, CaseIterable, Sendable {
    case right = "R", left = "L"
    var label: String { self == .right ? "Right" : "Left" }
}

struct ReconstructedMotion: Codable, Sendable {
    enum CodingKeys: String, CodingKey {
        case modelVersion, sourceTimeOrigin, batTrack, bodyBat, times, positions, bases, embedding, battingSide
        case inferenceSeconds, modelLoadSeconds, preparationSeconds, totalProcessingSeconds, stopToVisibleSeconds
    }
    var modelVersion = "hitting-ios-handoff-v1"
    var sourceTimeOrigin: Double = 0
    var batTrack: BatTrack? = nil
    var bodyBat: BodyBatMotionData? = nil // v2 raw output and observation provenance; absent in v1 saves.
    let times: [Double]
    let positions: [Float] // [Q,26,3], restored to the declared original side.
    let bases: [Float] // [Q,26,3,3], raw row-major coefficients, not rotations.
    let embedding: [Float]
    let battingSide: BattingSide
    let inferenceSeconds: Double
    let modelLoadSeconds: Double // Initial load, even if it completed during preview.
    let preparationSeconds: Double
    var totalProcessingSeconds: Double = 0
    var stopToVisibleSeconds: Double? = nil
}

struct MotionFailure: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
    init(_ reason: String) { self.reason = reason }
}

struct MotionInput: Decodable, Sendable {
    var detectorModelID: String? = nil
    var detectorWeightsSHA256: String? = nil
    var xy: [[[Double?]]]
    var valid: [[Bool]]
    var timestamps: [Double]
    var queryElapsed: [Double]
    var width: Double
    var height: Double
    var side: BattingSide
    init(xy: [[[Double?]]], valid: [[Bool]], timestamps: [Double], queryElapsed: [Double], width: Double, height: Double, side: BattingSide) {
        self.xy = xy; self.valid = valid; self.timestamps = timestamps; self.queryElapsed = queryElapsed
        self.width = width; self.height = height; self.side = side
    }
    enum CodingKeys: String, CodingKey { case xy, valid, timestamps = "time_seconds", queryElapsed = "query_time_seconds", video, side = "batting_side" }
    struct Video: Decodable { let width: Double; let height: Double }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        xy = try c.decode([[[Double?]]].self, forKey: .xy); valid = try c.decode([[Bool]].self, forKey: .valid)
        timestamps = try c.decode([Double].self, forKey: .timestamps)
        queryElapsed = try c.decode([Double].self, forKey: .queryElapsed)
        side = try c.decode(BattingSide.self, forKey: .side)
        let video = try c.decode(Video.self, forKey: .video); width = video.width; height = video.height
    }
    static func from(pose: PoseResult, side: BattingSide) throws -> MotionInput {
        // Reject ambiguity across the entire clip, rather than merging several people.
        guard !pose.frames.contains(where: { $0.people > 1 }) else {
            throw MotionFailure("More than one person appeared. Keep only the hitter in frame and try again. Your video is saved.")
        }
        var previous: (time: Double, center: CGPoint)?
        for frame in pose.frames {
            let torso = ["left_shoulder", "right_shoulder", "left_hip", "right_hip"].compactMap { frame.points[$0] }.filter(\.visible)
            if torso.count == 4 {
                let center = CGPoint(x: torso.map(\.x).reduce(0,+)/4, y: torso.map(\.y).reduce(0,+)/4)
                if let previous, hypot(center.x-previous.center.x, center.y-previous.center.y) > 0.15 + 0.5 * min(0.2, frame.time-previous.time) {
                    throw MotionFailure("The hitter moved out of view or changed. Keep one full body in frame and hold the phone steady. Your video is saved.")
                }
                previous = (frame.time, center)
            }
        }
        let pts = pose.frames.map(\.time)
        guard let first = pts.first, let last = pts.last else { throw MotionFailure("No body frames were found. Your video is saved.") }
        return MotionInput(xy: pose.frames.map { frame in MotionContract.inputNames.map { name in
            guard let p = frame.points[name] else { return [nil,nil] }
            return [p.x,p.y]
        } }, valid: pose.frames.map { frame in MotionContract.inputNames.map { frame.points[$0]?.visible == true } },
        timestamps: pts, queryElapsed: try MotionPreparation.queryGrid(duration: last-first),
        width: pose.displayWidth, height: pose.displayHeight, side: side)
    }
    static func example(bundle: Bundle = .main) throws -> MotionInput {
        guard let url = bundle.url(forResource: "example-input", withExtension: "json") else { throw MotionFailure("The model test fixture is missing.") }
        return try JSONDecoder().decode(MotionInput.self, from: Data(contentsOf: url))
    }
    func fixturePose() -> PoseResult {
        let first = timestamps.first ?? 0
        let frames = timestamps.indices.map { i in
            let points = Dictionary(uniqueKeysWithValues: MotionContract.inputNames.indices.compactMap { j -> (String, PosePoint)? in
                guard valid[i][j], let x = xy[i][j][0], let y = xy[i][j][1] else { return nil }
                return (MotionContract.inputNames[j], PosePoint(x: x, y: y, confidence: 1))
            })
            return PoseFrame(time: timestamps[i]-first, points: points, people: 1)
        }
        return PoseResult(frames: frames, duration: CapturePolicy.duration, width: Int(width), height: Int(height), displayWidth: width, displayHeight: height, nominalFPS: 60, measuredFPS: 60, selectedCaptureMode: "Synthetic model fixture · simulated video")
    }
}

struct MotionScaler: Decodable { let x_mean: [Float]; let x_std: [Float] }
struct PreparedMotion {
    let x: [Float]; let time: [Float]; let frame: [Float]; let query: [Float]; let times: [Double]
    let origin: [Double]; let scale: Double
}

enum MotionContract {
    static let inputNames = ["left_shoulder","right_shoulder","left_elbow","right_elbow","left_wrist","right_wrist","left_hip","right_hip","left_knee","right_knee","left_ankle","right_ankle"]
    static let jointNames = ["Hips","JointSpine","Spine","Neck","JointHead","Head","JointLeftUpperArm","LeftUpperArm","LeftForearm","LeftWrist","LeftHand","JointRightUpperArm","RightUpperArm","RightForearm","RightWrist","RightHand","JointLeftThigh","LeftThigh","LeftShin","LeftAnkle","LeftFoot","JointRightThigh","RightThigh","RightShin","RightAnkle","RightFoot"]
    static let opposite = [0,1,2,3,4,5,11,12,13,14,15,6,7,8,9,10,21,22,23,24,25,16,17,18,19,20]
    static func restore(positions: [Float], bases: [Float], side: BattingSide) -> (positions: [Float], bases: [Float]) {
        guard side == .left else { return (positions,bases) }
        precondition(positions.count % 78 == 0 && bases.count == positions.count*3)
        var p = positions, b = bases
        for q in 0..<positions.count/78 { for j in 0..<26 {
            let source = opposite[j]
            for axis in 0..<3 { p[q*78+j*3+axis] = positions[q*78+source*3+axis] * (axis == 0 ? -1 : 1) }
            for row in 0..<3 { for col in 0..<3 {
                b[q*234+j*9+row*3+col] = bases[q*234+source*9+row*3+col] * ((row == 0) == (col == 0) ? 1 : -1)
            } }
        } }
        return (p,b)
    }
}

enum MotionPreparation {
    static func increasing<T: BinaryFloatingPoint>(_ values: [T]) -> Bool {
        values.allSatisfy(\.isFinite) && zip(values,values.dropFirst()).allSatisfy { $1 > $0 }
    }
    static func queryGrid(duration: Double) throws -> [Double] {
        guard duration.isFinite, duration > 0, duration*240 < 2304 else { throw MotionFailure("This clip has unsupported timing. Record a new two-second swing.") }
        var times = (0...Int(floor(duration*240))).map { Double($0)/240 }
        // End exactly on the last observed source PTS. Never extrapolate to asset duration.
        if let last = times.last, Float(duration) > Float(last) { times.append(duration) }
        else if times.count > 1 { times[times.count-1] = duration }
        return times
    }
    static func prepare(_ input: MotionInput, scaler: MotionScaler, pointCount: Int = 12) throws -> PreparedMotion {
        // v1 and v2 use the identical body-only normalization. Only the channel
        // count differs; the extra v2 tip never enters the support fit.
        guard pointCount == 12 || pointCount == 13 else { throw MotionFailure("Unsupported landmark contract.") }
        let coordinates = pointCount * 2, channels = pointCount * 3
        let t = input.xy.count, q = input.queryElapsed.count
        guard (2...2304).contains(t), (1...2304).contains(q), input.valid.count == t, input.timestamps.count == t,
              input.width.isFinite, input.height.isFinite, input.width > 0, input.height > 0 else { throw MotionFailure("Unsupported motion shape or image dimensions. Record a new two-second swing.") }
        guard scaler.x_mean.count == coordinates, scaler.x_std.count == coordinates, scaler.x_mean.allSatisfy(\.isFinite), scaler.x_std.allSatisfy({ $0.isFinite && $0 > 0 }) else { throw MotionFailure("The bundled motion scaler is invalid.") }
        guard increasing(input.timestamps), increasing(input.queryElapsed) else { throw MotionFailure("The clip timestamps must increase without duplicates.") }
        let duration = input.timestamps[t-1]-input.timestamps[0]
        guard input.queryElapsed.allSatisfy({ $0 >= 0 && $0 <= duration + 1e-6 }) else { throw MotionFailure("Motion queries extend beyond the recorded frames.") }
        let times = input.queryElapsed.map { min($0,duration) }
        let time = input.timestamps.map { Float($0-input.timestamps[0]) }, query = times.map(Float.init)
        guard increasing(time), increasing(query) else { throw MotionFailure("Clip timestamps are too close to represent reliably.") }
        let aspect = input.width/input.height
        let order = input.side == .left ? Array([1,0,3,2,5,4,7,6,9,8,11,10,12].prefix(pointCount)) : Array(0..<pointCount)
        var points = Array(repeating: Array(repeating: [0.0,0.0], count: pointCount), count: t)
        var available = Array(repeating: Array(repeating: false, count: pointCount), count: t)
        for i in 0..<t {
            guard input.xy[i].count == pointCount, input.valid[i].count == pointCount else { throw MotionFailure("\(pointCount) landmarks and masks are required per frame.") }
            for j in 0..<pointCount {
                let source = order[j]
                guard input.xy[i][source].count == 2 else { throw MotionFailure("Each landmark needs two coordinates.") }
                if input.valid[i][source], let x = input.xy[i][source][0], let y = input.xy[i][source][1], x.isFinite, y.isFinite {
                    guard (0...1).contains(x), (0...1).contains(y) else { throw MotionFailure("Out-of-frame landmarks must be marked unavailable.") }
                    available[i][j] = true
                    points[i][j] = [(input.side == .left ? 1-x : x)*aspect,y]
                }
            }
        }
        let support = [0,1,6,7,8,9,10,11]
        var scales: [Double] = [], origin: [Double]?
        func distance(_ a: [Double], _ b: [Double]) -> Double { hypot(a[0]-b[0],a[1]-b[1]) }
        for i in 0..<t where support.allSatisfy({ available[i][$0] }) {
            let p = points[i], shoulder = [(points[i][0][0]+points[i][1][0])/2,(points[i][0][1]+points[i][1][1])/2]
            let hip = [(p[6][0]+p[7][0])/2,(p[6][1]+p[7][1])/2]
            if origin == nil { origin = hip }
            scales.append(distance(shoulder,hip) + (distance(p[6],p[8])+distance(p[8],p[10])+distance(p[7],p[9])+distance(p[9],p[11]))/2)
        }
        guard let origin, !scales.isEmpty else { throw MotionFailure("Keep both shoulders, hips, knees and ankles visible together. Your video is saved; try again with your full body in frame.") }
        scales.sort()
        let scale = scales.count % 2 == 1 ? scales[scales.count/2] : (scales[scales.count/2-1]+scales[scales.count/2])/2
        guard scale.isFinite, scale > 1e-8 else { throw MotionFailure("The body landmarks could not be normalized. Move into clear view and try again. Your video is saved.") }
        var x = [Float](repeating: 0, count: t*channels)
        for i in 0..<t { for j in 0..<pointCount where available[i][j] {
            for axis in 0..<2 {
                let channel = 2*j+axis
                x[i*channels+channel] = (Float((points[i][j][axis]-origin[axis])/scale)-scaler.x_mean[channel])/scaler.x_std[channel]
            }
            x[i*channels+coordinates+j] = 1
        } }
        guard x.allSatisfy(\.isFinite) else { throw MotionFailure("The normalized landmarks are invalid.") }
        return PreparedMotion(x: x,time: time,frame: Array(repeating: 1,count: t),query: query,times: times,origin: origin,scale: scale)
    }
}

actor HittingMotionEngine {
    static let shared = HittingMotionEngine()
    private var model: MLModel?
    private var scaler: MotionScaler?
    private var loadSeconds = 0.0
    static func seconds(since start: ContinuousClock.Instant) -> Double {
        let c = start.duration(to: .now).components; return Double(c.seconds)+Double(c.attoseconds)/1e18
    }
    func prewarm() throws {
        if model != nil { return }
        let start = ContinuousClock.now
        guard let modelURL = Bundle.main.url(forResource: "HittingMotion", withExtension: "mlmodelc"),
              let scalerURL = Bundle.main.url(forResource: "scaler", withExtension: "json"),
              let schemaURL = Bundle.main.url(forResource: "schema", withExtension: "json") else { throw MotionFailure("The bundled motion model is missing.") }
        let schema = try JSONSerialization.jsonObject(with: Data(contentsOf: schemaURL)) as? [String:Any]
        let input = schema?["input"] as? [String:Any], output = schema?["output"] as? [String:Any]
        let landmarks = input?["landmark_schema"] as? [String:Any]
        guard schema?["version"] as? String == "hitting-ios-handoff-v1", landmarks?["names"] as? [String] == MotionContract.inputNames,
              output?["joint_order"] as? [String] == MotionContract.jointNames,
              output?["opposite_indices"] as? [Int] == MotionContract.opposite else { throw MotionFailure("The bundled motion schema does not match this app.") }
        let decoded = try JSONDecoder().decode(MotionScaler.self, from: Data(contentsOf: scalerURL))
        let config = MLModelConfiguration(); config.computeUnits = .cpuAndGPU
        let loaded = try MLModel(contentsOf: modelURL, configuration: config)
        let expected = Set(["x","time","frame","query_time"])
        guard Set(loaded.modelDescription.inputDescriptionsByName.keys) == expected,
              expected.allSatisfy({ loaded.modelDescription.inputDescriptionsByName[$0]?.multiArrayConstraint?.dataType == .float32 }) else { throw MotionFailure("The motion model input contract changed.") }
        scaler = decoded; model = loaded; loadSeconds = Self.seconds(since: start)
    }
    func predict(_ input: MotionInput) throws -> ReconstructedMotion {
        try Task.checkCancellation(); try prewarm(); try Task.checkCancellation()
        guard let model, let scaler else { throw MotionFailure("The motion model could not load.") }
        let start = ContinuousClock.now
        let p = try MotionPreparation.prepare(input,scaler: scaler)
        func array(_ values: [Float], _ shape: [Int]) throws -> MLMultiArray {
            let a = try MLMultiArray(shape: shape.map(NSNumber.init),dataType: .float32)
            let pointer = a.dataPointer.bindMemory(to: Float.self,capacity: values.count)
            values.withUnsafeBufferPointer { if let source = $0.baseAddress { pointer.update(from: source,count: values.count) } }
            return a
        }
        let provider = try MLDictionaryFeatureProvider(dictionary: ["x":array(p.x,[1,p.time.count,36]),"time":array(p.time,[1,p.time.count]),"frame":array(p.frame,[1,p.time.count]),"query_time":array(p.query,[1,p.query.count])])
        let preparationSeconds = Self.seconds(since: start)
        try Task.checkCancellation()
        let predictionStart = ContinuousClock.now
        let prediction = try model.prediction(from: provider)
        let inferenceSeconds = Self.seconds(since: predictionStart)
        try Task.checkCancellation()
        guard let physical = prediction.featureValue(for: "physical_y")?.multiArrayValue,
              let latent = prediction.featureValue(for: "embedding_512")?.multiArrayValue,
              physical.dataType == .float32, latent.dataType == .float32,
              physical.shape.map(\.intValue) == [1,p.query.count,312], latent.shape.map(\.intValue) == [1,512] else { throw MotionFailure("The motion model returned an invalid output shape.") }
        var positions = [Float](), bases = [Float]()
        positions.reserveCapacity(p.query.count*78); bases.reserveCapacity(p.query.count*234)
        for i in p.query.indices {
            for j in 0..<78 { positions.append(physical[[0,NSNumber(value:i),NSNumber(value:j)]].floatValue) }
            for j in 0..<234 { bases.append(physical[[0,NSNumber(value:i),NSNumber(value:78+j)]].floatValue) }
        }
        let embedding = (0..<512).map { latent[[0,NSNumber(value:$0)]].floatValue }
        guard positions.allSatisfy(\.isFinite), bases.allSatisfy(\.isFinite), embedding.allSatisfy(\.isFinite) else { throw MotionFailure("The model could not reconstruct this swing. Your video is saved; try again.") }
        let original = MotionContract.restore(positions: positions,bases: bases,side: input.side)
        return ReconstructedMotion(sourceTimeOrigin: input.timestamps[0],times:p.times,positions:original.positions,bases:original.bases,embedding:embedding,battingSide:input.side,inferenceSeconds:inferenceSeconds,modelLoadSeconds:loadSeconds,preparationSeconds:preparationSeconds)
    }
}
