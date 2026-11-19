import AVFoundation
import UIKit

// Invoked only by the explicit UI-test launch argument. This is not a pose-quality demonstration.
enum FixtureMovie {
    static func transform(degrees: Double, size: CGSize) -> CGAffineTransform {
        let rotation = CGAffineTransform(rotationAngle: degrees * .pi / 180)
        let bounds = CGRect(origin: .zero, size: size).applying(rotation).standardized
        return rotation.concatenating(CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
    }
    static func write(to url: URL, size: CGSize = CGSize(width: 960, height: 540), transform: CGAffineTransform = .identity, duration: Double = 2) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height])
        input.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height),
            kCVPixelBufferCGImageCompatibilityKey as String: true, kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ])
        writer.add(input); writer.startWriting(); writer.startSession(atSourceTime: .zero)
        for frame in 0..<Int((duration * 30).rounded()) {
            while !input.isReadyForMoreMediaData {
                if writer.status == .failed { throw writer.error! }
                try await Task.sleep(for: .milliseconds(2))
            }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            guard let buffer else { throw NSError(domain: "Fixture", code: 1) }
            CVPixelBufferLockBaseAddress(buffer, [])
            let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                    bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)!
            context.setFillColor(UIColor(red: 0.06, green: 0.13, blue: 0.18, alpha: 1).cgColor)
            context.fill(CGRect(origin: .zero, size: size))
            context.setFillColor(UIColor.systemMint.cgColor)
            context.fill(CGRect(x: 20 + Double(frame) * 4, y: 30, width: 80, height: 80))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 30)) else { throw writer.error! }
        }
        input.markAsFinished(); writer.endSession(atSourceTime: CMTime(seconds: duration, preferredTimescale: 30))
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error! }
    }
}
