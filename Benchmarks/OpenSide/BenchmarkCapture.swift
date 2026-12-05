import AVFoundation
import QuartzCore
import CoreMotion

/// Drive the rear LED off the capture queue so device configuration can't stall the writer.
private final class CaptureTorchCues: @unchecked Sendable {
    private let queue = DispatchQueue(label: "fanlab.capture.torch", qos: .userInitiated)
    private var setLight: (@Sendable (Bool) -> Void)?
    private var generation: UInt64 = 0
    private var lit = false
    private var afterDark: (@Sendable () -> Void)?

    func configure(setLight: @escaping @Sendable (Bool) -> Void) {
        queue.async { self.setLight = setLight }
    }

    func pulse(count: Int, finished: (@Sendable () -> Void)? = nil) {
        queue.async {
            self.reset()
            guard self.setLight != nil else { finished?(); return }
            self.afterDark = finished
            self.flash(remaining: count, generation: self.generation)
        }
    }

    func cancel() { queue.async { self.reset() } }

    private func reset() {
        generation &+= 1
        if lit { setLight?(false); lit = false }
        let completion = afterDark
        afterDark = nil
        completion?()
    }

    private func flash(remaining: Int, generation: UInt64) {
        guard self.generation == generation, let setLight else { return }
        setLight(true)
        lit = true
        queue.asyncAfter(deadline: .now() + .milliseconds(90)) {
            guard self.generation == generation else { return }
            setLight(false)
            self.lit = false
            if remaining == 1 { self.reset(); return }
            self.queue.asyncAfter(deadline: .now() + .milliseconds(110)) {
                self.flash(remaining: remaining - 1, generation: generation)
            }
        }
    }
}

struct CapturedBenchmark {
    let url: URL
    let lastFrameArrival: Double
    let fileReady: Double
    let duration: Double
    let droppedFrames: Int
    var exposureMetrics: [String: Double] = [:]
}

/// Interactive recording tolerates transient drops. Explicit camera benchmarks require exact cadence.
final class BenchmarkCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "fanlab.benchmark.capture", qos: .userInitiated)
    private var configured = false
    private var camera: AVCaptureDevice?
    private let torch = CaptureTorchCues()
    private var pendingEndFlash: URL?
    private var recordingStarted: (@MainActor @Sendable () -> Void)?
    private var recordingStopped: (@MainActor @Sendable () -> Void)?
    private var exposureSettings = CameraExposureSettings()
    private var recordingExposure = CameraExposureSettings()
    private var exposureMeasurements = CameraExposureMeasurements()
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var liveWriter: LiveSwingMovieWriter?
    private var preparingWriter: CheckedContinuation<Void, Error>?
    private var continuation: CheckedContinuation<CapturedBenchmark, Error>?
    private var url: URL?
    private var count = 0, target = 120, dropped = 0
    private var firstPTS = 0.0, lastPTS = 0.0
    private let motion = CMMotionManager()
    private var takeLandscape: CaptureLandscape?

    private func currentLandscape() throws -> CaptureLandscape {
        guard let reading = motion.deviceMotion, ProcessInfo.processInfo.systemUptime - reading.timestamp < 1,
              let side = CaptureLandscape(gravityX: reading.gravity.x, gravityY: reading.gravity.y) else {
            throw BenchmarkFailure("Hold the phone in landscape and try again.")
        }
        return side
    }
    private let strictTiming: Bool = {
        let args = ProcessInfo.processInfo.arguments
        return zip(args, args.dropFirst()).contains { $0.0 == "-benchmark" && $0.1 == "camera" }
    }()

    /// Queue settings in UI order; an armed or active take keeps its original settings.
    func setExposure(_ settings: CameraExposureSettings) {
        guard !strictTiming else { return }
        queue.async {
            self.exposureSettings = settings
            guard self.session.isRunning, self.preparingWriter == nil, self.liveWriter == nil,
                  self.continuation == nil, let camera = self.camera else { return }
            // Preview is best effort. Arming the recording retries this and reports any error.
            try? settings.apply(to: camera)
        }
    }

    func exposureReading() async -> CameraExposureReading? {
        await withCheckedContinuation { resume in
            queue.async {
                let reading = self.session.isRunning ? self.camera.flatMap(CameraExposureReading.init(device:)) : nil
                resume.resume(returning: reading)
            }
        }
    }

    func prepare() async throws {
        guard await AVCaptureDevice.requestAccess(for: .video) else { throw BenchmarkFailure("Camera permission denied") }
        try await withCheckedThrowingContinuation { (resume: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    self.pendingEndFlash = nil
                    guard self.motion.isDeviceMotionAvailable else { throw BenchmarkFailure("Physical orientation sensing is required for camera timing") }
                    self.motion.deviceMotionUpdateInterval = 1.0/30
                    self.motion.startDeviceMotionUpdates()
                    if !self.configured {
                        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
                            throw BenchmarkFailure("A physical iPhone rear camera is required")
                        }
                        let maxWidth = self.strictTiming ? 3840 : 1920
                        let maxHeight = self.strictTiming ? 2160 : 1080
                        let formats = camera.formats.filter { format in
                            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                            return size.width <= maxWidth && size.height <= maxHeight && format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 60 && $0.maxFrameRate >= 60 }
                        }.sorted { a, b in
                            let x = CMVideoFormatDescriptionGetDimensions(a.formatDescription)
                            let y = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
                            return x.width * x.height > y.width * y.height
                        }
                        guard let format = formats.first else { throw BenchmarkFailure("Camera has no supported 60 fps format") }
                        self.session.beginConfiguration()
                        defer { self.session.commitConfiguration() }
                        self.session.sessionPreset = .inputPriority
                        let cameraInput = try AVCaptureDeviceInput(device: camera)
                        guard self.session.canAddInput(cameraInput) else { throw BenchmarkFailure("Cannot add camera") }
                        self.session.addInput(cameraInput)
                        try camera.lockForConfiguration()
                        camera.activeFormat = format
                        camera.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 60)
                        camera.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 60)
                        camera.unlockForConfiguration()
                        let output = AVCaptureVideoDataOutput()
                        guard self.session.canAddOutput(output) else { throw BenchmarkFailure("Cannot add video output") }
                        self.session.addOutput(output)
                        let nativeFormats = [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
                        let pixelFormat = self.strictTiming ? kCVPixelFormatType_32BGRA :
                            nativeFormats.first { output.availableVideoPixelFormatTypes.contains($0) } ?? kCVPixelFormatType_32BGRA
                        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat]
                        output.alwaysDiscardsLateVideoFrames = true
                        output.setSampleBufferDelegate(self, queue: self.queue)
                        if let connection = output.connection(with: .video) {
                            if connection.isVideoRotationAngleSupported(0) { connection.videoRotationAngle = 0 }
                            connection.automaticallyAdjustsVideoMirroring = false
                            connection.isVideoMirrored = false
                        }
                        self.camera = camera
                        if !self.strictTiming, camera.hasTorch {
                            self.torch.configure { on in
                                guard (!on || camera.isTorchAvailable), camera.isTorchModeSupported(on ? .on : .off),
                                      (try? camera.lockForConfiguration()) != nil else { return }
                                defer { camera.unlockForConfiguration() }
                                camera.torchMode = on ? .on : .off
                            }
                        }
                        self.configured = true
                    }
                    if !self.strictTiming, let camera = self.camera {
                        // Changing the active format resets the device's maximum exposure duration.
                        try self.exposureSettings.apply(to: camera)
                    }
                    self.session.startRunning()
                    resume.resume()
                } catch { resume.resume(throwing: error) }
            }
        }
    }

    /// The first preview sample supplies the real capture format. Its pixels never enter the take.
    func prepareRecording() async throws {
        guard !strictTiming else { return }
        try await withCheckedThrowingContinuation { (resume: CheckedContinuation<Void, Error>) in
            queue.async {
                guard self.session.isRunning, self.continuation == nil, self.preparingWriter == nil else {
                    resume.resume(throwing: BenchmarkFailure("Camera is not ready")); return
                }
                if self.liveWriter != nil { resume.resume(); return }
                guard let camera = self.camera else {
                    resume.resume(throwing: BenchmarkFailure("Camera is not configured")); return
                }
                do { try self.exposureSettings.apply(to: camera) }
                catch { resume.resume(throwing: error); return }
                self.recordingExposure = self.exposureSettings
                self.exposureMeasurements = CameraExposureMeasurements()
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("capture-\(UUID().uuidString).mov")
                self.url = url
                self.preparingWriter = resume
                self.queue.asyncAfter(deadline: .now() + 4) {
                    if self.preparingWriter != nil && self.url == url { self.fail(BenchmarkFailure("Camera preview timed out")) }
                }
            }
        }
    }

    func capture(count: Int,
                 onRecordingStarted: (@MainActor @Sendable () -> Void)? = nil,
                 onRecordingStopped: (@MainActor @Sendable () -> Void)? = nil) async throws -> CapturedBenchmark {
        try await prepareRecording()
        return try await withCheckedThrowingContinuation { resume in
            queue.async {
                guard self.continuation == nil, self.session.isRunning, self.strictTiming || self.liveWriter != nil else {
                    resume.resume(throwing: BenchmarkFailure("Camera is not ready")); return
                }
                self.count = 0; self.target = count; self.dropped = 0
                self.continuation = resume
                self.recordingStarted = self.strictTiming ? nil : onRecordingStarted
                self.recordingStopped = self.strictTiming ? nil : onRecordingStopped
                if self.strictTiming {
                    self.url = FileManager.default.temporaryDirectory.appendingPathComponent("capture-\(UUID().uuidString).mov")
                }
                let attempt = self.url
                self.queue.asyncAfter(deadline: .now() + 8) {
                    if self.continuation != nil && self.url == attempt { self.fail(BenchmarkFailure("Capture timed out")) }
                }
            }
        }
    }

    func stop() {
        torch.cancel()
        queue.async { self.fail(BenchmarkFailure("Camera recording stopped")) }
    }

    /// A completed file may already be solving while the final short torch pulse is active.
    func cancelLightCues() { torch.cancel() }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if continuation != nil && count < target { dropped += 1 }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        // Boundary is arrival of the last accepted frame on the capture queue, before encoding it.
        let arrival = CACurrentMediaTime()
        do {
            if let preparingWriter {
                guard let format = CMSampleBufferGetFormatDescription(sample), let url else {
                    throw BenchmarkFailure("Missing camera format")
                }
                let landscape = try currentLandscape()
                takeLandscape = landscape
                liveWriter = try LiveSwingMovieWriter(url: url, format: format, landscape: landscape)
                self.preparingWriter = nil
                preparingWriter.resume()
                return
            }
            guard continuation != nil, count < target else { return }
            let landscape = try currentLandscape()
            if strictTiming && count == 0 { takeLandscape = landscape }
            guard landscape == takeLandscape else {
                throw BenchmarkFailure("The phone rotated during capture. Hold it on one side for the full swing.")
            }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            guard pts.seconds.isFinite, let format = CMSampleBufferGetFormatDescription(sample), let url else {
                throw BenchmarkFailure("Missing camera sample metadata")
            }
            if let liveWriter {
                guard count == 0 || pts.seconds > lastPTS, try liveWriter.enqueue(sample) else {
                    dropped += 1
                    return
                }
                if count == 0 {
                    firstPTS = pts.seconds
                    torch.pulse(count: 2)
                    if let started = recordingStarted { DispatchQueue.main.async { started() } }
                    recordingStarted = nil
                }
                lastPTS = pts.seconds
                count += 1
                if (count - 1).isMultiple(of: 6) || count == target, let camera {
                    exposureMeasurements.append(CameraExposureReading(device: camera))
                }
                if count == target {
                    if let stopped = recordingStopped { DispatchQueue.main.async { stopped() } }
                    recordingStopped = nil
                    if camera?.hasTorch == true {
                        pendingEndFlash = url
                        torch.pulse(count: 1) { [weak self] in
                            guard let self else { return }
                            self.queue.async {
                                guard self.pendingEndFlash == url else { return }
                                self.pendingEndFlash = nil
                                // If encoding finished first, it already handed the file to inference.
                                if self.url == nil { self.session.stopRunning() }
                            }
                        }
                    }
                    let duration = lastPTS-firstPTS, dropped = self.dropped
                    let exposure = exposureMeasurements.metrics(for: recordingExposure)
                    liveWriter.finish(at: CMTimeAdd(pts, CMTime(value: 1, timescale: 60))) { error in
                        let ready = CACurrentMediaTime()
                        self.queue.async {
                            guard self.liveWriter === liveWriter, let resume = self.continuation else {
                                // A stop may reach the capture queue just after the encoder finishes.
                                if error == nil { try? FileManager.default.removeItem(at: url) }
                                return
                            }
                            if let error { self.fail(error); return }
                            self.liveWriter = nil; self.continuation = nil; self.url = nil
                            if self.pendingEndFlash == nil { self.session.stopRunning() }
                            self.motion.stopDeviceMotionUpdates()
                            resume.resume(returning: CapturedBenchmark(url: url, lastFrameArrival: arrival,
                                fileReady: ready, duration: duration, droppedFrames: dropped, exposureMetrics: exposure))
                        }
                    }
                }
                return
            }
            // Diagnostic camera runs time the original synchronous 4K encode and reject gaps.
            if writer == nil {
                let size = CMVideoFormatDescriptionGetDimensions(format)
                let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
                let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                    AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
                    AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 50_000_000,
                                                       AVVideoExpectedSourceFrameRateKey: 60]], sourceFormatHint: format)
                input.transform = landscape.movieTransform(size)
                input.expectsMediaDataInRealTime = true
                guard writer.canAdd(input) else { throw BenchmarkFailure("Camera format is unavailable for recording") }
                writer.add(input)
                guard writer.startWriting() else { throw writer.error ?? BenchmarkFailure("Cannot start capture writer") }
                self.writer = writer; self.input = input
            }
            guard let writer, let input, writer.status == .writing else {
                throw writer?.error ?? BenchmarkFailure("Camera recording could not continue")
            }
            if count > 0 && abs(pts.seconds - lastPTS - 1.0/60.0) > 0.002 {
                throw BenchmarkFailure("Camera frame gap: repeat this run; no timing accepted")
            }
            if dropped > 0 { throw BenchmarkFailure("Camera dropped a benchmark frame; repeat this run") }
            guard input.isReadyForMoreMediaData, count == 0 || pts.seconds > lastPTS else {
                throw BenchmarkFailure("Camera writer missed a benchmark frame; repeat this run")
            }
            if count == 0 {
                writer.startSession(atSourceTime: pts)
                firstPTS = pts.seconds
            }
            guard input.append(sample) else {
                throw writer.error ?? BenchmarkFailure("Could not encode the camera frame")
            }
            lastPTS = pts.seconds; count += 1
            if count == target, let resume = continuation {
                continuation = nil
                input.markAsFinished()
                writer.endSession(atSourceTime: CMTimeAdd(pts, CMTime(value: 1, timescale: 60)))
                let duration = lastPTS-firstPTS, dropped = self.dropped
                writer.finishWriting {
                    let ready = CACurrentMediaTime()
                    self.queue.async {
                        self.writer = nil; self.input = nil
                        self.session.stopRunning()
                        self.motion.stopDeviceMotionUpdates()
                        if writer.status == .completed {
                            resume.resume(returning: CapturedBenchmark(url: url, lastFrameArrival: arrival,
                                fileReady: ready, duration: duration, droppedFrames: dropped))
                        } else { resume.resume(throwing: writer.error ?? BenchmarkFailure("Capture file did not finish")) }
                    }
                }
            }
        } catch { fail(error) }
    }

    private func fail(_ error: Error) {
        pendingEndFlash = nil
        torch.cancel()
        recordingStarted = nil
        recordingStopped = nil
        let resume = continuation; continuation = nil
        let preparation = preparingWriter; preparingWriter = nil
        liveWriter?.cancel(); liveWriter = nil
        if resume != nil, let writer, writer.status == .writing { writer.cancelWriting() }
        writer = nil; input = nil
        url = nil
        session.stopRunning(); motion.stopDeviceMotionUpdates()
        preparation?.resume(throwing: error); resume?.resume(throwing: error)
    }
}
