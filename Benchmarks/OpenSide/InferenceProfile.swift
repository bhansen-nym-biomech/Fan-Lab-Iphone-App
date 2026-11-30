import Foundation
import QuartzCore

/// Each instance has one writer. A parallel frame gets a separate collector on each
/// branch, and the serial clip owner merges them after both branches have joined.
final class InferenceProfile: @unchecked Sendable {
    enum Stage: String, CaseIterable {
        case hitterInference = "hitter_inference", hitterProcessing = "hitter_processing"
        case bodyInference = "body_inference", bodyProcessing = "body_processing"
        case batInference = "bat_inference", batProcessing = "bat_processing"
        case redshiftInference = "redshift_inference", redshiftProcessing = "redshift_processing"
        case redshiftModelLoad = "redshift_model_load", gridResample = "grid_resample"
        case readerNextBuffer = "reader_next_buffer", uprightRender = "upright_render"

        var isPrediction: Bool {
            switch self {
            case .hitterInference, .bodyInference, .batInference, .redshiftInference: return true
            default: return false
            }
        }
    }

    @TaskLocal private static var current: InferenceProfile?
    private var samples: [Stage: [Double]] = [:]
    private let capturesProcessingIntervals: Bool
    private var processingIntervals: [(start: Double, end: Double)] = []
    private var batHitterBodyOverlap: Double = 0
    private var batBatchFrames = 0
    private var fullBatBatchCalls = 0
    private var lastBatBatchSize = 0
    private var freshHitterFrames = 0
    private var heldHitterFrames = 0
    private var missingHitterFrames = 0
    private var hitterReacquisitions = 0
    private var previousHitterMissing = false
    static var now: Double { CACurrentMediaTime() }

    private init(capturesProcessingIntervals: Bool = false) {
        self.capturesProcessingIntervals = capturesProcessingIntervals
    }

    struct FrameBranches: Sendable {
        let hitterBody = InferenceProfile(capturesProcessingIntervals: true)
        let bat = InferenceProfile(capturesProcessingIntervals: true)
    }

    static func makeFrameBranches() -> FrameBranches? {
        current == nil ? nil : FrameBranches()
    }

    static func onBranch<T>(_ branch: InferenceProfile?, _ run: () throws -> T) rethrows -> T {
        guard let branch else { return try run() }
        return try $current.withValue(branch) { try run() }
    }

    static func mergeFrame(_ branches: FrameBranches?) {
        guard let current, let branches else { return }
        for branch in [branches.hitterBody, branches.bat] {
            for (stage, values) in branch.samples {
                current.samples[stage, default: []].append(contentsOf: values)
            }
        }
        // Intervals within each branch are ordered and disjoint. Prediction
        // subintervals are already included in processing and are excluded here.
        for bat in branches.bat.processingIntervals {
            for other in branches.hitterBody.processingIntervals {
                current.batHitterBodyOverlap += max(0, min(bat.end, other.end) - max(bat.start, other.start))
            }
        }
    }

    static func collect(enabled: Bool, _ run: () throws -> BenchmarkCompletion) rethrows -> BenchmarkCompletion {
        guard enabled else { return try run() }
        let profile = InferenceProfile()
        var completion = try $current.withValue(profile) { try run() }
        completion.metrics.merge(profile.metrics) { _, measured in measured }
        return completion
    }

    static func measure<T>(_ stage: Stage, _ run: () throws -> T) rethrows -> T {
        guard let current else { return try run() }
        let start = now
        defer { current.record(stage, start: start, end: now) }
        return try run()
    }

    static func measureBatBatch<T>(frames: Int, _ run: () throws -> T) rethrows -> T {
        guard let current else { return try run() }
        let output = try measure(.batInference, run)
        current.batBatchFrames += frames
        current.lastBatBatchSize = frames
        if frames == 4 { current.fullBatBatchCalls += 1 }
        return output
    }

    static func finish(_ stage: Stage, since start: Double) {
        current?.record(stage, start: start, end: now)
    }

    static func recordFreshHitterBox(missing: Bool) {
        guard let current else { return }
        current.freshHitterFrames += 1
        if current.previousHitterMissing { current.hitterReacquisitions += 1 }
        if missing { current.missingHitterFrames += 1 }
        current.previousHitterMissing = missing
    }

    static func recordHeldHitterBox() {
        current?.heldHitterFrames += 1
    }

    private func record(_ stage: Stage, start: Double, end: Double) {
        samples[stage, default: []].append(end - start)
        if capturesProcessingIntervals && (stage == .batProcessing || stage == .hitterProcessing || stage == .bodyProcessing) {
            processingIntervals.append((start, end))
        }
    }

    private var metrics: [String: Double] {
        var result = ["inference_profile_version": 1.0, "bat_hitter_body_overlap_seconds": batHitterBodyOverlap]
        if lastBatBatchSize > 0 {
            result["bat_inference_frames"] = Double(batBatchFrames)
            result["bat_full_batch_calls"] = Double(fullBatBatchCalls)
            result["bat_last_batch_size"] = Double(lastBatBatchSize)
        }
        if freshHitterFrames > 0 {
            result["hitter_box_held_frames"] = Double(heldHitterFrames)
            result["hitter_box_missing_frames"] = Double(missingHitterFrames)
            result["hitter_locator_reacquisition_calls"] = Double(hitterReacquisitions)
        }
        for stage in Stage.allCases {
            let values = samples[stage] ?? []
            result[stage.rawValue + "_seconds"] = values.reduce(0, +)
            guard stage.isPrediction else { continue }
            result[stage.rawValue + "_calls"] = Double(values.count)
            guard !values.isEmpty else { continue }
            let sorted = values.sorted()
            for (suffix, fraction) in [("_p50_ms", 0.5), ("_p95_ms", 0.95)] {
                let index = fraction * Double(sorted.count - 1)
                let lower = Int(index), upper = Int(ceil(index))
                let seconds = sorted[lower] + (index - Double(lower)) * (sorted[upper] - sorted[lower])
                result[stage.rawValue + suffix] = seconds * 1000
            }
        }
        return result
    }
}
