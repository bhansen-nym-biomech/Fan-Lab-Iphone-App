import CoreML
import CoreGraphics
import CoreVideo
import Foundation

actor BatModelStore {
    static let shared = BatModelStore()
    private var model: MLModel?
    func makeDetector() throws -> BatDetector {
        if model == nil {
            guard let url = Bundle.main.url(forResource: "BatEndpoint", withExtension: "mlmodelc") else {
                throw NSError(domain: "FanLab.Bat", code: 1, userInfo: [NSLocalizedDescriptionKey: "The bat endpoint model is unavailable."])
            }
            let configuration = MLModelConfiguration(); configuration.computeUnits = .all
            model = try MLModel(contentsOf: url, configuration: configuration)
        }
        return try BatDetector(model: model!)
    }
}

/// Separate tip/knob detector. Images stay in the original, unmirrored camera
/// orientation for both batting sides; no body-model canonicalization is used.
final class BatDetector {
    static let inputSize = 768
    private let model: MLModel
    private let inputName: String
    private let outputName: String
    private let buffer: CVPixelBuffer
    init(model: MLModel) throws {
        self.model = model
        guard let input = model.modelDescription.inputDescriptionsByName.first(where: { $0.value.type == .image }),
              input.value.imageConstraint?.pixelsWide == Self.inputSize,
              input.value.imageConstraint?.pixelsHigh == Self.inputSize,
              let output = model.modelDescription.outputDescriptionsByName.first(where: { $0.value.type == .multiArray }) else {
            throw NSError(domain: "FanLab.Bat", code: 2, userInfo: [NSLocalizedDescriptionKey: "Unexpected bat model image contract."])
        }
        inputName = input.key; outputName = output.key
        var pixels: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, Self.inputSize, Self.inputSize, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary, &pixels)
        guard status == kCVReturnSuccess, let pixels else { throw NSError(domain: "FanLab.Bat", code: 3) }
        buffer = pixels
    }
    func detect(image: CGImage, time: Double, bodyPoints: [String: PosePoint] = [:]) throws -> BatDetection {
        let geometry = Self.letterbox(width: image.width, height: image.height)
        do {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: Self.inputSize, height: Self.inputSize,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info) else {
            throw NSError(domain: "FanLab.Bat", code: 4)
        }
        context.setFillColor(gray: 114.0 / 255, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: Self.inputSize, height: Self.inputSize))
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: geometry.left, y: Self.inputSize - geometry.top - geometry.height,
                                       width: geometry.width, height: geometry.height))
        }
        let prediction = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(pixelBuffer: buffer)]))
        guard let values = prediction.featureValue(for: outputName)?.multiArrayValue else { throw NSError(domain: "FanLab.Bat", code: 5) }
        return try Self.decode(values, time: time, width: image.width, height: image.height, bodyPoints: bodyPoints)
    }
    struct Letterbox {
        let width: Int, height: Int, left: Int, top: Int
        let ratio: Double
    }
    static func letterbox(width: Int, height: Int) -> Letterbox {
        let ratio = min(Double(inputSize) / Double(width), Double(inputSize) / Double(height))
        let scaledWidth = Int((Double(width) * ratio).rounded(.toNearestOrEven))
        let scaledHeight = Int((Double(height) * ratio).rounded(.toNearestOrEven))
        // Ultralytics centers the rounded image; odd residual pixels go right/bottom.
        return Letterbox(width: scaledWidth, height: scaledHeight, left: (inputSize - scaledWidth) / 2,
                         top: (inputSize - scaledHeight) / 2, ratio: ratio)
    }
    static func decode(_ values: MLMultiArray, time: Double, width: Int, height: Int, bodyPoints: [String: PosePoint] = [:]) throws -> BatDetection {
        let shape = values.shape.map(\.intValue)
        guard shape.count == 3, shape[0] == 1, shape[1] == 11, shape[2] > 0 else {
            throw NSError(domain: "FanLab.Bat", code: 6, userInfo: [NSLocalizedDescriptionKey: "Unexpected bat model output shape."])
        }
        guard values.dataType == .float32 else { throw NSError(domain: "FanLab.Bat", code: 7) }
        let strides = values.strides.map(\.intValue)
        let storage = values.dataPointer.assumingMemoryBound(to: Float.self)
        func value(_ channel: Int, _ candidate: Int) -> Float { storage[channel * strides[1] + candidate * strides[2]] }
        let box = letterbox(width: width, height: height)
        let aspect = Double(width) / Double(height)
        let wrists = [bodyPoints["left_wrist"], bodyPoints["right_wrist"]].compactMap { $0 }.filter(\.visible)
        var best = 0, confidence: Float = 0
        var associated: Int?, associatedScore: Float = -.infinity
        for candidate in 0..<shape[2] {
            let score = value(4, candidate)
            if score.isFinite && score > confidence { best = candidate; confidence = score }
            if score.isFinite, score >= 0.25, !wrists.isEmpty,
               value(7, candidate).isFinite, value(10, candidate).isFinite,
               value(7, candidate) >= 0.25, value(10, candidate) >= 0.25 {
                let x = (Double(value(8, candidate)) - Double(box.left)) / box.ratio / Double(width)
                let y = (Double(value(9, candidate)) - Double(box.top)) / box.ratio / Double(height)
                let tipX = (Double(value(5, candidate)) - Double(box.left)) / box.ratio / Double(width)
                let tipY = (Double(value(6, candidate)) - Double(box.top)) / box.ratio / Double(height)
                guard x.isFinite, y.isFinite, tipX.isFinite, tipY.isFinite,
                      (0...1).contains(x), (0...1).contains(y), (0...1).contains(tipX), (0...1).contains(tipY) else { continue }
                let distance = wrists.map { hypot(($0.x - x) * aspect, $0.y - y) }.min() ?? .infinity
                let rank = score - Float(distance)
                if distance <= 0.12, rank > associatedScore { associated = candidate; associatedScore = rank }
            }
        }
        if let associated { best = associated; confidence = value(4, associated) }
        guard confidence >= 0.15 else { return BatDetection(time: time, tip: nil, knob: nil, confidence: confidence) }
        func endpoint(_ channel: Int) -> BatPoint? {
            let x = (Double(value(channel, best)) - Double(box.left)) / box.ratio / Double(width)
            let y = (Double(value(channel + 1, best)) - Double(box.top)) / box.ratio / Double(height)
            let score = value(channel + 2, best)
            guard x.isFinite, y.isFinite, score.isFinite else { return nil }
            return BatPoint(x: x, y: y, confidence: score)
        }
        return BatDetection(time: time, tip: endpoint(5), knob: endpoint(8), confidence: confidence)
    }
}
