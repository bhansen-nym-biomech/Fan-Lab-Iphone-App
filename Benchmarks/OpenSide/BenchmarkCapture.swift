import AVFoundation
import QuartzCore
import CoreMotion

struct CapturedBenchmark {
    let url: URL
    let lastFrameArrival: Double
    let fileReady: Double
    let duration: Double
    let droppedFrames: Int
}

/// A small, separate capture harness. No production camera or detector settings change.
final class BenchmarkCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "fanlab.benchmark.capture", qos: .userInitiated)
    private var configured = false
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var continuation: CheckedContinuation<CapturedBenchmark, Error>?
    private var url: URL?
    private var count = 0, target = 120, dropped = 0
    private var firstPTS = 0.0, lastPTS = 0.0
    private let motion = CMMotionManager()

    func prepare() async throws {
        guard await AVCaptureDevice.requestAccess(for: .video) else { throw BenchmarkFailure("Camera permission denied") }
        try await withCheckedThrowingContinuation { (resume: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    guard self.motion.isDeviceMotionAvailable else { throw BenchmarkFailure("Physical orientation sensing is required for camera timing") }
                    self.motion.deviceMotionUpdateInterval = 1.0/30
                    self.motion.startDeviceMotionUpdates()
                    if !self.configured {
                        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
                            throw BenchmarkFailure("A physical iPhone rear camera is required")
                        }
                        let formats = camera.formats.filter { format in
                            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                            return size.width <= 3840 && size.height <= 2160 && format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 60 && $0.maxFrameRate >= 60 }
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
                        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                        output.alwaysDiscardsLateVideoFrames = true
                        output.setSampleBufferDelegate(self, queue: self.queue)
                        guard self.session.canAddOutput(output) else { throw BenchmarkFailure("Cannot add video output") }
                        self.session.addOutput(output)
                        if let connection = output.connection(with: .video) {
                            if connection.isVideoRotationAngleSupported(0) { connection.videoRotationAngle = 0 }
                            connection.automaticallyAdjustsVideoMirroring = false
                            connection.isVideoMirrored = false
                        }
                        self.configured = true
                    }
                    self.session.startRunning()
                    resume.resume()
                } catch { resume.resume(throwing: error) }
            }
        }
    }

    func capture(count: Int) async throws -> CapturedBenchmark {
        try await withCheckedThrowingContinuation { resume in
            queue.async {
                guard self.continuation == nil, self.session.isRunning else {
                    resume.resume(throwing: BenchmarkFailure("Camera is not ready")); return
                }
                self.count = 0; self.target = count; self.dropped = 0
                self.continuation = resume
                self.url = FileManager.default.temporaryDirectory.appendingPathComponent("capture-\(UUID().uuidString).mov")
                let attempt = self.url
                self.queue.asyncAfter(deadline: .now() + 8) {
                    if self.continuation != nil && self.url == attempt { self.fail(BenchmarkFailure("Capture timed out")) }
                }
            }
        }
    }

    func stop() { queue.async { self.session.stopRunning(); self.motion.stopDeviceMotionUpdates() } }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if continuation != nil { dropped += 1 }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        // Boundary is arrival of the last accepted frame on the capture queue, before encoding it.
        let arrival = CACurrentMediaTime()
        guard continuation != nil else { return }
        do {
            guard let orientation = motion.deviceMotion,
                  ProcessInfo.processInfo.systemUptime-orientation.timestamp < 1,
                  orientation.gravity.x < -0.65,
                  abs(orientation.gravity.x) > abs(orientation.gravity.y)+0.12 else {
                throw BenchmarkFailure("Hold landscape with the TOP of the phone to your LEFT throughout capture, then retry")
            }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            guard pts.seconds.isFinite, let format = CMSampleBufferGetFormatDescription(sample), let url else {
                throw BenchmarkFailure("Missing camera sample metadata")
            }
            if count == 0 {
                let size = CMVideoFormatDescriptionGetDimensions(format)
                let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
                let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                    AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
                    AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 50_000_000, AVVideoExpectedSourceFrameRateKey: 60]], sourceFormatHint: format)
                input.expectsMediaDataInRealTime = true
                writer.add(input)
                guard writer.startWriting() else { throw writer.error ?? BenchmarkFailure("Cannot start capture writer") }
                writer.startSession(atSourceTime: pts)
                self.writer = writer; self.input = input; firstPTS = pts.seconds
            } else if abs(pts.seconds - lastPTS - 1.0/60.0) > 0.002 {
                throw BenchmarkFailure("Camera frame gap: repeat this run; no timing accepted")
            }
            guard dropped == 0, let input, input.isReadyForMoreMediaData, input.append(sample) else {
                throw writer?.error ?? BenchmarkFailure("Camera/writer dropped a frame: repeat this run")
            }
            lastPTS = pts.seconds; count += 1
            if count == target, let writer, let resume = continuation {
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
        let resume = continuation; continuation = nil
        writer?.cancelWriting(); writer = nil; input = nil
        session.stopRunning(); motion.stopDeviceMotionUpdates(); resume?.resume(throwing: error)
    }
}
