import AVFoundation

enum CaptureLandscape: Equatable {
    case topLeft, topRight

    init?(gravityX: Double, gravityY: Double) {
        guard abs(gravityX) > 0.65, abs(gravityX) > abs(gravityY) + 0.12 else { return nil }
        self = gravityX < 0 ? .topLeft : .topRight
    }

    func movieTransform(_ size: CMVideoDimensions) -> CGAffineTransform {
        self == .topLeft ? .identity :
            CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: CGFloat(size.width), ty: CGFloat(size.height))
    }
}

/// The camera queue supplies frames in timestamp order. Encoder startup and backpressure
/// run on a separate queue. Only copied pixels, never the camera's surfaces, wait there.
final class LiveSwingMovieWriter: @unchecked Sendable {
    private let url: URL
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let pool: CVPixelBufferPool
    private let capacity: DispatchSemaphore
    private let allocationLimit: CFDictionary
    private let queue = DispatchQueue(label: "metsmocap.live-camera.encode", qos: .userInitiated)
    private let errorLock = NSLock()
    private var error: Error?
    // Accessed on the writer queue only after initialization.
    private var sessionStarted = false
    private var finishing = false
    private var delivered = false

    init(url: URL, format: CMFormatDescription, landscape: CaptureLandscape = .topLeft) throws {
        self.url = url
        let size = CMVideoFormatDescriptionGetDimensions(format)
        let pixelFormat = CMFormatDescriptionGetMediaSubType(format)
        guard size.width > 0, size.height > 0,
              [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
               kCVPixelFormatType_32BGRA].contains(pixelFormat) else {
            throw BenchmarkFailure("Unsupported camera recording format")
        }
        let pixels = Int(size.width) * Int(size.height)
        let bytesPerFrame = pixelFormat == kCVPixelFormatType_32BGRA ? pixels * 4 : pixels * 3 / 2
        let limit = max(2, min(48, 192 * 1024 * 1024 / bytesPerFrame))
        capacity = DispatchSemaphore(value: limit)
        allocationLimit = [kCVPixelBufferPoolAllocationThresholdKey: limit] as CFDictionary
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]
        var createdPool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &createdPool) == kCVReturnSuccess,
              let createdPool else { throw BenchmarkFailure("Could not allocate a camera frame pool") }
        pool = createdPool
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 16_000_000, AVVideoExpectedSourceFrameRateKey: 60]
        ])
        input.transform = landscape.movieTransform(size)
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attributes)
        guard writer.canAdd(input) else { throw BenchmarkFailure("Cannot configure the live movie encoder") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? BenchmarkFailure("Cannot prepare camera recording") }
    }

    /// Returns false when the bounded backlog is full. Callers retain actual frame timestamps.
    func enqueue(_ sample: CMSampleBuffer) throws -> Bool {
        if let failure = currentError { throw failure }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        guard pts.isNumeric else { throw BenchmarkFailure("Camera provided an invalid frame timestamp") }
        guard capacity.wait(timeout: .now()) == .success else { return false }
        var submitted = false
        defer { if !submitted { capacity.signal() } }
        guard let owned = try copyFrame(sample) else { return false }
        queue.async {
            defer { self.capacity.signal() }
            guard self.currentError == nil else { return }
            do { try self.append(owned, at: pts) }
            catch { self.remember(error); self.discard() }
        }
        submitted = true
        return true
    }

    private func copyFrame(_ sample: CMSampleBuffer) throws -> CVPixelBuffer? {
        guard let source = CMSampleBufferGetImageBuffer(sample) else {
            throw BenchmarkFailure("Missing camera image")
        }
        var raw: CVPixelBuffer?
        let allocation = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, allocationLimit, &raw)
        if allocation == kCVReturnWouldExceedAllocationThreshold { return nil }
        guard allocation == kCVReturnSuccess, let dest = raw,
              CVPixelBufferGetPixelFormatType(source) == CVPixelBufferGetPixelFormatType(dest),
              CVPixelBufferGetWidth(source) == CVPixelBufferGetWidth(dest),
              CVPixelBufferGetHeight(source) == CVPixelBufferGetHeight(dest),
              CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else {
            throw BenchmarkFailure("Could not copy camera image")
        }
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        guard CVPixelBufferLockBaseAddress(dest, []) == kCVReturnSuccess else {
            throw BenchmarkFailure("Could not map camera recording buffer")
        }
        defer { CVPixelBufferUnlockBaseAddress(dest, []) }
        let planes = CVPixelBufferGetPlaneCount(source)
        guard planes == CVPixelBufferGetPlaneCount(dest) else { throw BenchmarkFailure("Camera planes changed") }
        for plane in 0..<max(1, planes) {
            let planar = planes > 0
            let sourceAddress = planar ? CVPixelBufferGetBaseAddressOfPlane(source, plane) : CVPixelBufferGetBaseAddress(source)
            let destAddress = planar ? CVPixelBufferGetBaseAddressOfPlane(dest, plane) : CVPixelBufferGetBaseAddress(dest)
            guard let sourceAddress, let destAddress else { throw BenchmarkFailure("Camera image has no pixel storage") }
            let height = planar ? CVPixelBufferGetHeightOfPlane(source, plane) : CVPixelBufferGetHeight(source)
            let sourceStride = planar ? CVPixelBufferGetBytesPerRowOfPlane(source, plane) : CVPixelBufferGetBytesPerRow(source)
            let destStride = planar ? CVPixelBufferGetBytesPerRowOfPlane(dest, plane) : CVPixelBufferGetBytesPerRow(dest)
            if sourceStride == destStride {
                memcpy(destAddress, sourceAddress, sourceStride * height)
            } else {
                for row in 0..<height {
                    memcpy(destAddress.advanced(by: row * destStride), sourceAddress.advanced(by: row * sourceStride),
                           min(sourceStride, destStride))
                }
            }
        }
        CVBufferRemoveAllAttachments(dest)
        CVBufferPropagateAttachments(source, dest)
        return dest
    }

    private func append(_ frame: CVPixelBuffer, at pts: CMTime) throws {
        if !sessionStarted {
            writer.startSession(atSourceTime: pts)
            sessionStarted = true
        }
        let deadline = DispatchTime.now() + .seconds(2)
        while writer.status == .writing && !input.isReadyForMoreMediaData {
            if let failure = currentError { throw failure }
            guard DispatchTime.now() < deadline else { throw BenchmarkFailure("Camera encoder stopped accepting frames") }
            Thread.sleep(forTimeInterval: 0.002)
        }
        guard writer.status == .writing, adaptor.append(frame, withPresentationTime: pts) else {
            throw writer.error ?? BenchmarkFailure("Camera encoder rejected a frame at \(pts.seconds) s (writer state \(writer.status.rawValue))")
        }
    }

    func finish(at endTime: CMTime, completion: @escaping (Error?) -> Void) {
        queue.async {
            if let error = self.currentError { self.discard(); completion(error); return }
            guard self.sessionStarted, self.writer.status == .writing else {
                let error = self.writer.error ?? BenchmarkFailure("No camera frames were written")
                self.remember(error); self.discard(); completion(error); return
            }
            self.finishing = true
            self.input.markAsFinished()
            self.writer.endSession(atSourceTime: endTime)
            self.writer.finishWriting {
                self.queue.async {
                    self.finishing = false
                    let error = self.currentError ?? self.writer.error
                    guard self.writer.status == .completed, error == nil else {
                        let failure = error ?? BenchmarkFailure("Camera recording did not finish")
                        self.remember(failure); self.discard(); completion(failure); return
                    }
                    self.delivered = true
                    completion(nil)
                }
            }
        }
    }

    func cancel() {
        remember(BenchmarkFailure("Camera recording was cancelled"))
        queue.async { if !self.finishing { self.discard() } }
    }

    private var currentError: Error? {
        errorLock.lock()
        defer { errorLock.unlock() }
        return error
    }

    private func remember(_ failure: Error) {
        errorLock.lock()
        defer { errorLock.unlock() }
        if error == nil { error = failure }
    }

    private func discard() {
        guard !delivered else { return }
        if writer.status == .writing { writer.cancelWriting() }
        try? FileManager.default.removeItem(at: url)
    }
}
