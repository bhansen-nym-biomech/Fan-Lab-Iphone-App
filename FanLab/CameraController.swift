import AVFoundation
import Foundation

// Session and recording state are confined to queue; UI callbacks run on main.
final class CameraController: NSObject, AVCaptureFileOutputRecordingDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "fanlab.camera", qos: .userInitiated)
    private let output = AVCaptureMovieFileOutput()
    private var configured = false
    private(set) var device: AVCaptureDevice?
    struct Recording { let url: URL; let exposure: CaptureExposure? }
    private var completion: ((Result<Recording, Error>) -> Void)?
    private var exposureCompletion: ((Result<CaptureExposureSettings, Error>) -> Void)?
    private var exposureID: UUID?
    private var exposureSettings: CaptureExposureSettings?
    private var exposureCapture: CaptureExposure?
    private var recordingStartedAt: TimeInterval?
    private var exposureTimer: DispatchSourceTimer?
    var onExposureUpdate: ((ExposureReading, Bool) -> Void)?
    private var started: (() -> Void)?
    private var recordingID: UUID?
    private var recordingURL: URL?
    private var observers: [NSObjectProtocol] = []
    var onInterruption: ((String) -> Void)?
    private(set) var mode = "Camera not configured"

    override init() {
        super.init()
        for name in [AVCaptureSession.wasInterruptedNotification, AVCaptureSession.runtimeErrorNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: session, queue: nil) { [weak self] _ in
                DispatchQueue.main.async { self?.onInterruption?("Camera interrupted. Keep Fan Lab open and try again.") }
            })
        }
    }
    deinit { exposureTimer?.cancel(); observers.forEach(NotificationCenter.default.removeObserver) }

    func prepare() async throws -> String {
        let authorized: Bool
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: authorized = true
        case .notDetermined: authorized = await AVCaptureDevice.requestAccess(for: .video)
        default: authorized = false
        }
        guard authorized else { throw failure("Allow Camera access in Settings to record a swing.") }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    if !self.configured { try self.configure() }
                    try self.enablePreviewExposure()
                    if !self.session.isRunning { self.session.startRunning() }
                    guard self.session.isRunning else { throw self.failure("Camera could not start. Try again.") }
                    self.startExposureObservations()
                    continuation.resume(returning: self.mode)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func configure() throws {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            throw failure("No rear camera is available. Run Fan Lab on an iPhone.")
        }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.inputs.forEach(session.removeInput)
        session.outputs.forEach(session.removeOutput)
        session.sessionPreset = .inputPriority
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input), session.canAddOutput(output) else { throw failure("Camera recording is unavailable.") }
        session.addInput(input)
        session.addOutput(output)
        let candidates = device.formats.enumerated().map { index, format in
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return CapturePolicy.Format(index: index, width: Int(size.width), height: Int(size.height),
                                        fps: format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0)
        }
        guard let selected = CapturePolicy.best(candidates) else { throw failure("No supported video format found.") }
        try device.lockForConfiguration()
        device.activeFormat = device.formats[selected.index]
        let frameDuration = device.activeFormat.videoSupportedFrameRateRanges.min { $0.minFrameDuration.seconds < $1.minFrameDuration.seconds }!.minFrameDuration
        device.activeVideoMinFrameDuration = frameDuration
        device.activeVideoMaxFrameDuration = frameDuration
        if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
        if device.isExposureModeSupported(.continuousAutoExposure) {
            device.exposureMode = .continuousAutoExposure
            device.activeMaxExposureDuration = Self.previewExposureLimit(device)
        }
        if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { device.whiteBalanceMode = .continuousAutoWhiteBalance }
        if device.isLowLightBoostSupported { device.automaticallyEnablesLowLightBoostWhenAvailable = false }
        device.unlockForConfiguration()
        if let connection = output.connection(with: .video) {
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
            if connection.isVideoStabilizationSupported { connection.preferredVideoStabilizationMode = .off }
            if output.availableVideoCodecTypes.contains(.hevc) {
                output.setOutputSettings([AVVideoCodecKey: AVVideoCodecType.hevc], for: connection)
            }
        }
        output.maxRecordedDuration = CMTime(seconds: CapturePolicy.cameraLimit, preferredTimescale: 600)
        output.movieFragmentInterval = .invalid
        let actual = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        mode = "\(actual.width) × \(actual.height) · \(String(format: "%.0f", 1 / device.activeVideoMinFrameDuration.seconds)) fps" + (selected.is4K ? " · 4K" : " · 4K unavailable")
        self.device = device
        configured = true
        NSLog("Fan Lab selected capture: %@", mode)
    }

    func record(to url: URL, orientation: CameraOrientationSnapshot, onStarted: @escaping () -> Void) async throws -> Recording {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard self.session.isRunning, !self.output.isRecording, self.completion == nil else {
                    continuation.resume(throwing: self.failure("Camera is not ready. Try again.")); return
                }
                guard let connection = self.output.connection(with: .video),
                      connection.isVideoRotationAngleSupported(orientation.rotationDegrees) else {
                    continuation.resume(throwing: self.failure("The camera cannot apply this orientation. Please try again.")); return
                }
                guard let exposure = self.exposureSettings, let reading = self.readExposure(),
                      reading.mode == "custom", ExposurePolicy.matchesTarget(duration: reading.durationSeconds, iso: reading.iso, selectedISO: exposure.selectedISO) else {
                    continuation.resume(throwing: self.failure("The 1/1000-second shutter is not ready. Try again.")); return
                }
                self.exposureCapture = CaptureExposure(settings: exposure, samples: [])
                connection.videoRotationAngle = orientation.rotationDegrees
                self.started = onStarted
                let recordingID = UUID()
                self.recordingID = recordingID
                self.recordingURL = url
                self.completion = { continuation.resume(with: $0) }
                NSLog("Fan Lab capture orientation: interface=%@ physical=%@ capture=%.0f preview=%@ canvas=%.0f source=%@", orientation.interfaceOrientation, orientation.physicalOrientation, orientation.rotationDegrees, String(describing: orientation.previewRotationDegrees), orientation.canvasRotationDegrees, orientation.source)
                self.output.startRecording(to: url, recordingDelegate: self)
                // A hardware failure must not leave the UI indefinitely recording.
                self.queue.asyncAfter(deadline: .now() + 8) { [weak self] in
                    guard let self, self.recordingID == recordingID, self.completion != nil else { return }
                    if self.output.isRecording { self.output.stopRecording() }
                    self.finish(.failure(self.failure("Recording timed out. Try again.")))
                }
            }
        }
    }


    // Called before the spoken countdown. AE meters at a short shutter, then
    // both duration and numeric ISO are fixed for the entire recording.
    func lockSportsExposure() async throws -> CaptureExposureSettings {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard self.exposureCompletion == nil, let device = self.device,
                      self.session.isRunning, !self.output.isRecording else {
                    continuation.resume(throwing: self.failure("Camera exposure is not ready. Try again.")); return
                }
                guard device.isExposureModeSupported(.custom),
                      ExposurePolicy.supportsTarget(minimum: device.activeFormat.minExposureDuration.seconds,
                                                    maximum: device.activeFormat.maxExposureDuration.seconds) else {
                    continuation.resume(throwing: self.failure("This camera format cannot record at 1/1000 second.")); return
                }
                let id = UUID(); self.exposureID = id
                self.exposureCompletion = { continuation.resume(with: $0) }
                do { try self.enablePreviewExposure() }
                catch { self.finishExposure(.failure(error)); return }
                let now = ProcessInfo.processInfo.systemUptime
                self.waitForMetering(id: id, deadline: now + 1.2, readyAfter: now + 0.25, stableSamples: 0)
            }
        }
    }
    private static func previewExposureLimit(_ device: AVCaptureDevice) -> CMTime {
        let target = CMTime(value: 1, timescale: 1000)
        if target < device.activeFormat.minExposureDuration { return device.activeFormat.minExposureDuration }
        if target > device.activeFormat.maxExposureDuration { return device.activeFormat.maxExposureDuration }
        return target
    }
    private func enablePreviewExposure() throws {
        guard let device, device.isExposureModeSupported(.continuousAutoExposure) else {
            throw failure("Automatic light metering is unavailable.")
        }
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        device.exposureMode = .continuousAutoExposure
        device.activeMaxExposureDuration = Self.previewExposureLimit(device)
        exposureSettings = nil
    }
    private func waitForMetering(id: UUID, deadline: TimeInterval, readyAfter: TimeInterval, stableSamples: Int) {
        guard exposureID == id, let device else { return }
        guard let metered = readExposure() else {
            if ProcessInfo.processInfo.systemUptime < deadline {
                queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.waitForMetering(id: id, deadline: deadline, readyAfter: readyAfter, stableSamples: 0) }
            } else { finishExposure(.failure(failure("The camera did not return valid exposure readings. Try again."))) }
            return
        }
        let stable = metered.adjusting || ProcessInfo.processInfo.systemUptime < readyAfter ? 0 : stableSamples + 1
        if stable < 2, ProcessInfo.processInfo.systemUptime < deadline {
            queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.waitForMetering(id: id, deadline: deadline, readyAfter: readyAfter, stableSamples: stable)
            }
            return
        }
        guard let iso = ExposurePolicy.isoForFixedShutter(meteredISO: metered.iso, meteredDuration: metered.durationSeconds,
                                                         minimum: device.activeFormat.minISO, maximum: device.activeFormat.maxISO) else {
            finishExposure(.failure(failure("The camera did not return valid light metering. Try again."))); return
        }
        let minimumISO = device.activeFormat.minISO, maximumISO = device.activeFormat.maxISO
        let minimumDuration = device.activeFormat.minExposureDuration.seconds, maximumDuration = device.activeFormat.maxExposureDuration.seconds
        do {
            try device.lockForConfiguration()
            device.setExposureModeCustom(duration: CMTime(value: 1, timescale: 1000), iso: iso.selected) { [weak self] _ in
                guard let self else { return }
                self.queue.async {
                    guard self.exposureID == id else { return }
                    guard let applied = self.readExposure(), applied.mode == "custom",
                          ExposurePolicy.matchesTarget(duration: applied.durationSeconds, iso: applied.iso, selectedISO: iso.selected) else {
                        self.finishExposure(.failure(self.failure("The camera could not confirm the 1/1000-second shutter. Try again."))); return
                    }
                    let settings = CaptureExposureSettings(targetDurationSeconds: ExposurePolicy.targetDuration,
                        requestedISO: iso.requested, selectedISO: iso.selected, minimumISO: minimumISO, maximumISO: maximumISO,
                        minimumDurationSeconds: minimumDuration, maximumDurationSeconds: maximumDuration,
                        meteringSettled: stable >= 2, metered: metered, applied: applied)
                    self.exposureSettings = settings
                    self.observeExposure()
                    self.finishExposure(.success(settings))
                }
            }
            device.unlockForConfiguration()
        } catch { finishExposure(.failure(error)); return }
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.exposureID == id else { return }
            self.finishExposure(.failure(self.failure("Camera exposure setup timed out. Try again.")))
        }
    }
    private func finishExposure(_ result: Result<CaptureExposureSettings, Error>) {
        let callback = exposureCompletion
        exposureCompletion = nil; exposureID = nil
        callback?(result)
    }
    private func readExposure() -> ExposureReading? {
        guard let device else { return nil }
        let duration = device.exposureDuration.seconds
        guard duration.isFinite, duration > 0, device.iso.isFinite, device.exposureTargetOffset.isFinite else { return nil }
        let mode: String
        switch device.exposureMode { case .custom: mode = "custom"; case .continuousAutoExposure: mode = "continuousAutoExposure"; case .autoExpose: mode = "autoExpose"; default: mode = "locked" }
        return ExposureReading(timeFromRecordingStart: recordingStartedAt.map { max(0, ProcessInfo.processInfo.systemUptime - $0) },
            durationSeconds: duration, iso: device.iso, targetOffsetEV: device.exposureTargetOffset, mode: mode,
            adjusting: device.isAdjustingExposure, minimumFrameDurationSeconds: device.activeVideoMinFrameDuration.seconds,
            maximumFrameDurationSeconds: device.activeVideoMaxFrameDuration.seconds, focusMode: String(describing: device.focusMode),
            lensPosition: device.lensPosition, whiteBalanceMode: String(describing: device.whiteBalanceMode))
    }
    private func startExposureObservations() {
        exposureTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 0.2)
        timer.setEventHandler { [weak self] in self?.observeExposure() }
        exposureTimer = timer; timer.resume()
    }
    private func observeExposure() {
        guard let reading = readExposure() else { return }
        if recordingStartedAt != nil { exposureCapture?.samples.append(reading) }
        let lowLight = ExposurePolicy.needsMoreLight(requestedISO: exposureSettings?.requestedISO ?? reading.iso,
            maximumISO: device?.activeFormat.maxISO ?? reading.iso, reading: reading)
        DispatchQueue.main.async { [weak self] in self?.onExposureUpdate?(reading, lowLight) }
    }

    func stop() {
        queue.async {
            self.finishExposure(.failure(self.failure("Exposure setup cancelled.")))
            self.exposureTimer?.cancel(); self.exposureTimer = nil
            if self.output.isRecording { self.output.stopRecording() }
            if self.session.isRunning { self.session.stopRunning() }
        }
    }
    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
        queue.async {
            guard self.recordingURL == fileURL else { return }
            self.recordingStartedAt = ProcessInfo.processInfo.systemUptime
            self.observeExposure()
            let callback = self.started; DispatchQueue.main.async { callback?() }
        }
    }
    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo url: URL, from connections: [AVCaptureConnection], error: Error?) {
        queue.async {
            guard self.recordingURL == url else { return }
            if let error = error as NSError?, !(error.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool ?? false) {
                self.finish(.failure(error))
            } else {
                self.observeExposure()
                self.finish(.success(Recording(url: url, exposure: self.exposureCapture)))
            }
        }
    }
    private func finish(_ result: Result<Recording, Error>) {
        let callback = completion; completion = nil; started = nil; recordingID = nil; recordingURL = nil
        recordingStartedAt = nil; exposureCapture = nil
        callback?(result)
    }
    private func failure(_ message: String) -> NSError { NSError(domain: "FanLab.Camera", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
}
