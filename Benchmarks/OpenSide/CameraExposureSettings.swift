import AVFoundation

enum CameraShutterLimit: Int, CaseIterable, Sendable {
    case automatic = 0
    case oneFiveHundredth = 500
    case oneThousandth = 1000
    case oneFifteenHundredth = 1500
    case oneTwoThousandth = 2000
}

enum CameraISO: Int, CaseIterable, Sendable {
    case automatic = 0
    case iso100 = 100, iso200 = 200, iso400 = 400, iso800 = 800
    case iso1600 = 1600, iso3200 = 3200

    static func supportedRange(on camera: AVCaptureDevice) -> ClosedRange<Float>? {
        guard camera.isExposureModeSupported(.custom) else { return nil }
        let low = camera.activeFormat.minISO, high = camera.activeFormat.maxISO
        guard low.isFinite, high.isFinite, low > 0, high >= low else { return nil }
        return low...high
    }
}

struct CameraExposureSettings: Equatable, Sendable {
    var shutter: CameraShutterLimit = .oneThousandth
    var bias: Float = -0.5
    var iso: CameraISO = .automatic

    var usesManualISO: Bool { shutter != .automatic && iso != .automatic }

    /// An invalid CMTime restores AVFoundation's automatic limit for this format.
    func durationLimit(minimum: CMTime, maximum: CMTime) -> CMTime {
        guard shutter != .automatic, minimum.isNumeric, maximum.isNumeric,
              minimum > .zero, maximum >= minimum else { return .invalid }
        // Custom exposure longer than the frame interval lowers the capture frame rate.
        let ceiling = min(maximum, CMTime(value: 1, timescale: 60))
        guard minimum <= ceiling else { return .invalid }
        let wanted = CMTime(value: 1, timescale: Int32(shutter.rawValue))
        return min(ceiling, max(minimum, wanted))
    }

    func apply(to camera: AVCaptureDevice) throws {
        try camera.lockForConfiguration()
        defer { camera.unlockForConfiguration() }
        let format = camera.activeFormat
        let duration = durationLimit(minimum: format.minExposureDuration, maximum: format.maxExposureDuration)
        if usesManualISO, duration.isNumeric, let range = CameraISO.supportedRange(on: camera) {
            let gain = min(range.upperBound, max(range.lowerBound, Float(iso.rawValue)))
            camera.setExposureModeCustom(duration: duration, iso: gain, completionHandler: nil)
            return
        }
        guard camera.isExposureModeSupported(.continuousAutoExposure) else { return }
        // An earlier custom request may still be settling when the user switches to Auto ISO.
        camera.exposureMode = .continuousAutoExposure
        camera.activeMaxExposureDuration = duration
        let target = min(camera.maxExposureTargetBias, max(camera.minExposureTargetBias, bias.isFinite ? bias : 0))
        camera.setExposureTargetBias(target, completionHandler: nil)
    }
}

/// These are current device readings at observation time, not image EXIF.
struct CameraExposureReading: Sendable {
    let exposureSeconds: Double
    let iso: Double
    let appliedBias: Double
    let effectiveMaxSeconds: Double?
    let continuousAutoExposure: Bool
    let manualExposure: Bool
    let manualISORange: ClosedRange<Float>?

    init?(device: AVCaptureDevice) {
        let duration = device.exposureDuration.seconds
        let iso = Double(device.iso)
        let bias = Double(device.exposureTargetBias)
        guard duration.isFinite, duration > 0, iso.isFinite, iso > 0, bias.isFinite else { return nil }
        self.exposureSeconds = duration
        self.iso = iso
        self.appliedBias = bias
        self.continuousAutoExposure = device.exposureMode == .continuousAutoExposure
        self.manualExposure = device.exposureMode == .custom
        self.manualISORange = CameraISO.supportedRange(on: device)
        let maximum = device.activeMaxExposureDuration.seconds
        self.effectiveMaxSeconds = continuousAutoExposure && maximum.isFinite && maximum > 0 ? maximum : nil
    }
}

struct CameraExposureMeasurements {
    private var readings: [CameraExposureReading] = []

    mutating func append(_ reading: CameraExposureReading?) {
        if let reading { readings.append(reading) }
    }

    func metrics(for settings: CameraExposureSettings) -> [String: Double] {
        var result: [String: Double] = [
            "camera_requested_shutter_denominator": Double(settings.shutter.rawValue),
            "camera_requested_bias_ev": Double(settings.bias),
            "camera_requested_iso": Double(settings.iso.rawValue),
            "camera_exposure_sample_count": Double(readings.count)
        ]
        guard let last = readings.last else { return result }
        let durations = readings.map(\.exposureSeconds).sorted()
        let gains = readings.map(\.iso).sorted()
        let lower = (readings.count - 1) / 2, upper = readings.count / 2
        result["camera_exposure_seconds_median"] = (durations[lower] + durations[upper]) / 2
        result["camera_exposure_seconds_max"] = durations.last
        result["camera_iso_median"] = (gains[lower] + gains[upper]) / 2
        if last.manualExposure {
            result["camera_effective_manual_iso"] = last.iso
            result["camera_effective_manual_shutter_seconds"] = last.exposureSeconds
        } else {
            result["camera_actual_bias_ev"] = last.appliedBias
        }
        result["camera_manual_exposure"] = last.manualExposure ? 1 : 0
        result["camera_effective_max_exposure_seconds"] = last.effectiveMaxSeconds
        result["camera_continuous_auto_exposure"] = last.continuousAutoExposure ? 1 : 0
        return result
    }
}
