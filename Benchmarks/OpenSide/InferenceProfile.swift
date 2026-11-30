import Foundation
import QuartzCore

/// An instance belongs to one synchronous clip on the serial inference worker.
/// Task-local binding keeps independent runs isolated without changing model APIs.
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
    static var now: Double { CACurrentMediaTime() }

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
        defer { current.samples[stage, default: []].append(now - start) }
        return try run()
    }

    static func finish(_ stage: Stage, since start: Double) {
        current?.samples[stage, default: []].append(now - start)
    }

    private var metrics: [String: Double] {
        var result = ["inference_profile_version": 1.0]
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
