import Foundation

struct ExposureReading: Codable, Sendable {
    let timeFromRecordingStart: Double?
    var observedAtUnixSeconds: Double = Date().timeIntervalSince1970
    let durationSeconds: Double
    let iso: Float
    let targetOffsetEV: Float
    let mode: String
    let adjusting: Bool
    let minimumFrameDurationSeconds: Double
    let maximumFrameDurationSeconds: Double
    let focusMode: String
    let lensPosition: Float
    let whiteBalanceMode: String

    var shutterText: String { durationSeconds > 0 ? "1/\(Int((1 / durationSeconds).rounded())) s" : "Unavailable" }
    var summary: String { "\(shutterText) · ISO \(Int(iso.rounded()))" }
}
struct CaptureExposureSettings: Codable, Sendable {
    let targetDurationSeconds: Double
    let requestedISO: Float
    let selectedISO: Float
    let minimumISO: Float
    let maximumISO: Float
    let minimumDurationSeconds: Double
    let maximumDurationSeconds: Double
    let meteringSettled: Bool
    let metered: ExposureReading
    let applied: ExposureReading
    var moreLightNeeded: Bool {
        ExposurePolicy.needsMoreLight(requestedISO: requestedISO, maximumISO: maximumISO, reading: applied)
    }
}
struct CaptureExposure: Codable, Sendable {
    let settings: CaptureExposureSettings
    var samples: [ExposureReading]
    var measurement = "Device exposure observations, not exposure metadata for each encoded video frame"
}
enum ExposurePolicy {
    static let targetDuration = 1.0 / 1000
    static func supportsTarget(minimum: Double, maximum: Double) -> Bool {
        minimum.isFinite && maximum.isFinite && minimum > 0 && maximum >= minimum
        && targetDuration >= minimum && targetDuration <= maximum
    }
    static func isoForFixedShutter(meteredISO: Float, meteredDuration: Double, minimum: Float, maximum: Float) -> (requested: Float, selected: Float)? {
        guard meteredISO.isFinite, meteredISO > 0, meteredDuration.isFinite, meteredDuration > 0,
              minimum.isFinite, maximum.isFinite, minimum > 0, maximum >= minimum else { return nil }
        let requested = Float(Double(meteredISO) * meteredDuration / targetDuration)
        guard requested.isFinite else { return nil }
        return (requested, min(maximum, max(minimum, requested)))
    }
    static func matchesTarget(duration: Double, iso: Float, selectedISO: Float) -> Bool {
        duration.isFinite && iso.isFinite
        && abs(duration - targetDuration) <= max(0.000001, targetDuration * 0.02)
        && abs(iso - selectedISO) <= max(1, selectedISO * 0.05)
    }
    static func needsMoreLight(requestedISO: Float, maximumISO: Float, reading: ExposureReading) -> Bool {
        requestedISO > maximumISO || (reading.iso >= maximumISO * 0.98 && reading.targetOffsetEV < -0.7)
    }
}
