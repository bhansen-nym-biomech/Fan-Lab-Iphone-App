import Foundation
import CoreML

/// Preserves the decoder output before any handedness or display transform.
/// Input availability is observation provenance, never output confidence.
struct BodyBatMotionData: Codable, Sendable {
    let checkpointStep: Int
    let checkpointSHA256: String
    let modelWeightsSHA256: String
    let canonicalPhysical: [Float] // [Q,336], inverse-scaled, raw row-major bases
    let batPositions: [Float] // [Q,2,3], original side, Knob then Top
    let batBases: [Float] // [Q,2,3,3], original side, raw row-major coefficients
    let observedTimestamps: [Double]
    let canonicalAvailability: [[Bool]] // [T,13], after finite checks and side swap
    let tipAvailabilityPolicy: String
    let detectorModelID: String?
    let detectorWeightsSHA256: String?
    let normalizationOrigin: [Double]
    let normalizationScale: Double
}

extension ReconstructedMotion {
    // Older recordings need neither v2 fields nor timing fields introduced later.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        modelVersion = try c.decodeIfPresent(String.self, forKey: .modelVersion) ?? "hitting-ios-handoff-v1"
        sourceTimeOrigin = try c.decodeIfPresent(Double.self, forKey: .sourceTimeOrigin) ?? 0
        batTrack = try c.decodeIfPresent(BatTrack.self, forKey: .batTrack)
        bodyBat = try c.decodeIfPresent(BodyBatMotionData.self, forKey: .bodyBat)
        times = try c.decode([Double].self, forKey: .times)
        positions = try c.decode([Float].self, forKey: .positions)
        bases = try c.decode([Float].self, forKey: .bases)
        embedding = try c.decode([Float].self, forKey: .embedding)
        battingSide = try c.decode(BattingSide.self, forKey: .battingSide)
        inferenceSeconds = try c.decode(Double.self, forKey: .inferenceSeconds)
        modelLoadSeconds = try c.decodeIfPresent(Double.self, forKey: .modelLoadSeconds) ?? 0
        preparationSeconds = try c.decodeIfPresent(Double.self, forKey: .preparationSeconds) ?? 0
        totalProcessingSeconds = try c.decodeIfPresent(Double.self, forKey: .totalProcessingSeconds) ?? 0
        stopToVisibleSeconds = try c.decodeIfPresent(Double.self, forKey: .stopToVisibleSeconds)
    }

    /// A display view of direct decoder endpoints. The stored legacy fit is used
    /// only for old clips; no camera fit, length prior or smoothing enters v2.
    var displayBatTrack: BatTrack? {
        guard let data = bodyBat else { return batTrack }
        guard data.batPositions.count == times.count * 6 else { return nil }
        let frames = times.indices.map { i -> Bat3DFrame in
            let b = i * 6, p = data.batPositions
            return Bat3DFrame(time: times[i], tip: SIMD3(p[b+3],p[b+4],p[b+5]),
                              knob: SIMD3(p[b],p[b+1],p[b+2]), residual: nil, status: "Model estimate")
        }
        return BatTrack(modelID: BodyBatContract.version, modelWeightsSHA256: data.modelWeightsSHA256,
                        preprocessingVersion: "body-normalized-13-point-v2",
                        selectionPolicy: "Direct joint body/bat decoder; no calibrated output confidence",
                        raw: [], frames: frames, length: nil, fitRMSE: nil,
                        note: "Body and bat are estimated together from the full clip.", sourceTimeOrigin: sourceTimeOrigin)
    }
}

enum BodyBatContract {
    static let version = "hitting-body-bat-ios-v2"
    static let checkpointStep = 199624
    static let checkpointSHA256 = "aa1dddf17da92464eccfa198abbc49fe06b750a5929a1d9d7f6dffdd5ae2b74e"
    static let modelWeightsSHA256 = "2db11e854acc2ded25348a46186d59f232ffb7a12aa9930fbefda51d1cd17e9a"
    static let tipPolicy = "Exact source PTS (tolerance 1e-6 s); finite detector confidence >=0.25 and finite in-frame tip confidence >=0.25; knob not required; no temporal fill. Thresholds are app policy, not calibrated model confidence."

    static func validateSchema(_ url: URL) throws {
        let schema = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String:Any]
        let input = schema?["input"] as? [String:Any], output = schema?["output"] as? [String:Any]
        let checkpoint = schema?["checkpoint"] as? [String:Any]
        guard schema?["version"] as? String == version,
              checkpoint?["source_checkpoint_step"] as? Int == checkpointStep,
              checkpoint?["source_checkpoint_sha256"] as? String == checkpointSHA256,
              checkpoint?["model_weights_sha256"] as? String == modelWeightsSHA256,
              input?["landmarks"] as? [String] == MotionContract.inputNames + ["bat_tip"],
              output?["joint_order"] as? [String] == MotionContract.jointNames,
              output?["opposite_indices"] as? [Int] == MotionContract.opposite,
              output?["bat_order"] as? [String] == ["Knob","Top"],
              output?["body_positions"] as? [Int] == [0,78],
              output?["body_basis"] as? [Int] == [78,312],
              output?["bat_positions"] as? [Int] == [312,318],
              output?["bat_basis"] as? [Int] == [318,336] else {
            throw MotionFailure("The bundled body and bat schema does not match this app.")
        }
    }

    static func restoreBat(positions: [Float], bases: [Float], side: BattingSide) -> (positions: [Float], bases: [Float]) {
        guard side == .left else { return (positions,bases) }
        // Mirror world and local x axes; Knob and Top never change identities.
        let p = positions.enumerated().map { $0.element * ($0.offset % 3 == 0 ? -1 : 1) }
        let b = bases.enumerated().map { i, value in
            value * ((i % 9 / 3 == 0) == (i % 3 == 0) ? 1 : -1)
        }
        return (p,b)
    }
}

extension MotionInput {
    static func bodyBat(pose: PoseResult, side: BattingSide) throws -> MotionInput {
        var input = try from(pose: pose, side: side)
        if pose.batDetections != nil {
            input.detectorModelID = "bat-20261109T164108Z"
            input.detectorWeightsSHA256 = "551e793cc59c9b8129b5be0dca139ec8f506127838cade2fde35ce441ecc35e6"
        }
        // A timestamp join prevents a missing detector row from shifting every
        // following observation. Ambiguous duplicate PTS rows are unavailable.
        let detections = (pose.batDetections ?? []).filter { $0.time.isFinite }.sorted { $0.time < $1.time }
        var cursor = 0
        for i in input.timestamps.indices {
            let time = input.timestamps[i], epsilon = 0.000001
            while cursor < detections.count && detections[cursor].time < time - epsilon { cursor += 1 }
            let matches = cursor < detections.count && abs(detections[cursor].time - time) <= epsilon
            let duplicate = cursor + 1 < detections.count && abs(detections[cursor+1].time - time) <= epsilon
            let detection = matches && !duplicate ? detections[cursor] : nil
            let good = detection.map { $0.confidence.isFinite && $0.confidence >= 0.25 && $0.tip?.usable == true } ?? false
            let tip = good ? detection?.tip : nil
            input.xy[i].append([tip?.x, tip?.y]); input.valid[i].append(good)
        }
        return input
    }
}

actor BodyBatMotionEngine {
    static let shared = BodyBatMotionEngine()
    private var model: MLModel?
    private var scaler: MotionScaler?
    private var loadSeconds = 0.0

    func prewarm() throws {
        guard model == nil else { return }
        let start = ContinuousClock.now
        guard let modelURL = Bundle.main.url(forResource: "HittingBatMotion", withExtension: "mlmodelc"),
              let scalerURL = Bundle.main.url(forResource: "scaler", withExtension: "json", subdirectory: "body-bat-v2"),
              let schemaURL = Bundle.main.url(forResource: "schema", withExtension: "json", subdirectory: "body-bat-v2") else {
            throw MotionFailure("The bundled body and bat model is missing.")
        }
        try BodyBatContract.validateSchema(schemaURL)
        let decoded = try JSONDecoder().decode(MotionScaler.self, from: Data(contentsOf: scalerURL))
        let config = MLModelConfiguration(); config.computeUnits = .cpuAndGPU
        let loaded = try MLModel(contentsOf: modelURL, configuration: config)
        let expected = Set(["x","time","frame","query_time"])
        guard Set(loaded.modelDescription.inputDescriptionsByName.keys) == expected,
              expected.allSatisfy({ loaded.modelDescription.inputDescriptionsByName[$0]?.multiArrayConstraint?.dataType == .float32 }),
              loaded.modelDescription.inputDescriptionsByName["x"]?.multiArrayConstraint?.shape.last?.intValue == 39 else {
            throw MotionFailure("The body and bat model input contract changed.")
        }
        scaler = decoded; model = loaded; loadSeconds = HittingMotionEngine.seconds(since: start)
    }

    func predict(_ input: MotionInput) throws -> ReconstructedMotion {
        try Task.checkCancellation(); try prewarm(); try Task.checkCancellation()
        guard let model, let scaler else { throw MotionFailure("The body and bat model could not load.") }
        let start = ContinuousClock.now
        let p = try MotionPreparation.prepare(input, scaler: scaler, pointCount: 13)
        func array(_ values: [Float], _ shape: [Int]) throws -> MLMultiArray {
            let a = try MLMultiArray(shape: shape.map(NSNumber.init), dataType: .float32)
            values.withUnsafeBufferPointer { source in
                if let source = source.baseAddress { a.dataPointer.assumingMemoryBound(to: Float.self).update(from: source, count: values.count) }
            }
            return a
        }
        let provider = try MLDictionaryFeatureProvider(dictionary: ["x":array(p.x,[1,p.time.count,39]),
            "time":array(p.time,[1,p.time.count]), "frame":array(p.frame,[1,p.time.count]), "query_time":array(p.query,[1,p.query.count])])
        let preparationSeconds = HittingMotionEngine.seconds(since: start)
        try Task.checkCancellation()
        let predictionStart = ContinuousClock.now
        let prediction = try model.prediction(from: provider)
        let inferenceSeconds = HittingMotionEngine.seconds(since: predictionStart)
        try Task.checkCancellation()
        guard let physical = prediction.featureValue(for: "physical_y")?.multiArrayValue,
              let latent = prediction.featureValue(for: "embedding_512")?.multiArrayValue,
              physical.dataType == .float32, latent.dataType == .float32,
              physical.shape.map(\.intValue) == [1,p.query.count,336], latent.shape.map(\.intValue) == [1,512] else {
            throw MotionFailure("The body and bat model returned an invalid output shape.")
        }
        let raw = p.query.indices.flatMap { i in (0..<336).map { physical[[0,NSNumber(value:i),NSNumber(value:$0)]].floatValue } }
        let embedding = (0..<512).map { latent[[0,NSNumber(value:$0)]].floatValue }
        guard raw.allSatisfy(\.isFinite), embedding.allSatisfy(\.isFinite) else {
            throw MotionFailure("The model could not reconstruct this swing. Your video is saved; try again.")
        }
        func slice(_ range: Range<Int>) -> [Float] { p.query.indices.flatMap { i in Array(raw[(i*336+range.lowerBound)..<(i*336+range.upperBound)]) } }
        let body = MotionContract.restore(positions: slice(0..<78), bases: slice(78..<312), side: input.side)
        let bat = BodyBatContract.restoreBat(positions: slice(312..<318), bases: slice(318..<336), side: input.side)
        let data = BodyBatMotionData(checkpointStep: BodyBatContract.checkpointStep, checkpointSHA256: BodyBatContract.checkpointSHA256,
            modelWeightsSHA256: BodyBatContract.modelWeightsSHA256, canonicalPhysical: raw, batPositions: bat.positions, batBases: bat.bases,
            observedTimestamps: input.timestamps, canonicalAvailability: p.time.indices.map { i in (0..<13).map { p.x[i*39+26+$0] == 1 } },
            tipAvailabilityPolicy: BodyBatContract.tipPolicy, detectorModelID: input.detectorModelID,
            detectorWeightsSHA256: input.detectorWeightsSHA256, normalizationOrigin: p.origin, normalizationScale: p.scale)
        return ReconstructedMotion(modelVersion: BodyBatContract.version, sourceTimeOrigin: input.timestamps[0], bodyBat: data,
            times: p.times, positions: body.positions, bases: body.bases, embedding: embedding, battingSide: input.side,
            inferenceSeconds: inferenceSeconds, modelLoadSeconds: loadSeconds, preparationSeconds: preparationSeconds)
    }
}
