import XCTest
import CoreML
import ImageIO
@testable import FanLab

final class BatDetectorTests: XCTestCase {
    func testFixedSquareLetterboxKeepsOriginalImageCoordinates() throws {
        let landscape = BatDetector.letterbox(width: 1920, height: 1080)
        XCTAssertEqual(landscape.width, 768); XCTAssertEqual(landscape.height, 432)
        XCTAssertEqual(landscape.left, 0); XCTAssertEqual(landscape.top, 168)
        let portrait = BatDetector.letterbox(width: 1080, height: 1920)
        XCTAssertEqual(portrait.left, 168); XCTAssertEqual(portrait.top, 0)
        let array = try MLMultiArray(shape: [1, 11, 3], dataType: .float32)
        for index in 0..<array.count { array[index] = 0 }
        func set(_ channel: Int, _ value: Double) { array[channel * 3 + 1] = NSNumber(value: value) }
        set(4, 0.8); set(5, 192); set(6, 276); set(7, 0.98)
        set(8, 384); set(9, 492); set(10, 0.99)
        let decoded = try BatDetector.decode(array, time: 12.345, width: 1920, height: 1080)
        XCTAssertEqual(decoded.time, 12.345)
        XCTAssertEqual(try XCTUnwrap(decoded.tip).x, 0.25, accuracy: 0.00001)
        XCTAssertEqual(try XCTUnwrap(decoded.tip).y, 0.25, accuracy: 0.00001)
        XCTAssertEqual(try XCTUnwrap(decoded.knob).x, 0.5, accuracy: 0.00001)
        XCTAssertEqual(try XCTUnwrap(decoded.knob).y, 0.75, accuracy: 0.00001)
    }
    func testMissingDetectionAndUnexpectedTensorAreRejected() throws {
        let empty = try MLMultiArray(shape: [1, 11, 2], dataType: .float32)
        for index in 0..<empty.count { empty[index] = 0 }
        let frame = try BatDetector.decode(empty, time: 0, width: 1920, height: 1080)
        XCTAssertNil(frame.tip); XCTAssertNil(frame.knob)
        let wrong = try MLMultiArray(shape: [1, 56, 2], dataType: .float32)
        XCTAssertThrowsError(try BatDetector.decode(wrong, time: 0, width: 1920, height: 1080))
    }
    func testPaddedOutputStridesAreReadAsPhysicalStorage() throws {
        let pointer = UnsafeMutablePointer<Float>.allocate(capacity: 55)
        pointer.initialize(repeating: 0, count: 55)
        pointer[4 * 5 + 2] = 0.8
        pointer[5 * 5 + 2] = 192; pointer[6 * 5 + 2] = 276; pointer[7 * 5 + 2] = 0.95
        pointer[8 * 5 + 2] = 384; pointer[9 * 5 + 2] = 492; pointer[10 * 5 + 2] = 0.96
        let array = try MLMultiArray(dataPointer: pointer, shape: [1, 11, 3], dataType: .float32, strides: [55, 5, 1], deallocator: { $0.deallocate() })
        let detection = try BatDetector.decode(array, time: 0.7, width: 1920, height: 1080)
        XCTAssertEqual(try XCTUnwrap(detection.tip).x, 0.25, accuracy: 0.00001)
        XCTAssertEqual(try XCTUnwrap(detection.knob).y, 0.75, accuracy: 0.00001)
    }

    func testAssociationDoesNotLetUnusableCloserCandidateHideReliableAlternative() throws {
        let array = try MLMultiArray(shape: [1, 11, 3], dataType: .float32)
        for index in 0..<array.count { array[index] = 0 }
        func set(_ channel: Int, _ candidate: Int, _ value: Double) { array[channel * 3 + candidate] = NSNumber(value: value) }
        for candidate in 0..<3 {
            set(5, candidate, 300); set(6, candidate, 250); set(7, candidate, 0.99)
            set(8, candidate, 384); set(9, candidate, 384); set(10, candidate, 0.99)
        }
        set(4, 0, 0.24) // Closest to wrist, but below tracking acceptance.
        set(4, 1, 0.30); set(8, 1, 414.24) // 0.07 image-height units away.
        set(4, 2, 0.95); set(5, 2, -100) // Strong score with out-of-frame tip.
        let body = ["left_wrist": PosePoint(x: 0.5, y: 0.5, confidence: 0.9)]
        let detection = try BatDetector.decode(array, time: 0, width: 1920, height: 1080, bodyPoints: body)
        XCTAssertEqual(detection.confidence, 0.30, accuracy: 0.00001)
        XCTAssertGreaterThan(try XCTUnwrap(detection.knob).x, 0.5)
    }

    func testNativeRealImagePreparationAndCoreMLParity() throws {
        let bundle = Bundle(for: Self.self)
        guard let referenceURL = bundle.url(forResource: "bat-native-reference", withExtension: "json") else {
            throw XCTSkip("Optional private real-image parity fixture is not included in the public repository.")
        }
        let reference = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: referenceURL)) as? [String: Any])
        let expected = try XCTUnwrap(reference["pytorch"] as? [String: Any])
        let expectedTip = try XCTUnwrap(expected["tip"] as? [Double])
        let expectedKnob = try XCTUnwrap(expected["knob"] as? [Double])
        let modelURL = try XCTUnwrap(Bundle.main.url(forResource: "BatEndpoint", withExtension: "mlmodelc"))
        var results: [[String: Any]] = []
        for (name, units) in [("CPU", MLComputeUnits.cpuOnly), ("Runtime", .all)] {
            let configuration = MLModelConfiguration(); configuration.computeUnits = units
            let detector = try BatDetector(model: MLModel(contentsOf: modelURL, configuration: configuration))
            for file in ["bat-parity-square", "bat-parity-source"] {
                let url = try XCTUnwrap(bundle.url(forResource: file, withExtension: "png"))
                let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
                let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
                let start = Date()
                let detection = try detector.detect(image: image, time: 0)
                let tip = try XCTUnwrap(detection.tip), knob = try XCTUnwrap(detection.knob)
                func original(_ p: BatPoint) -> [Double] {
                    file == "bat-parity-square" ? [p.x * 768 / 0.4, (p.y * 768 - 168) / 0.4] : [p.x * 1920, p.y * 1080]
                }
                let t = original(tip), k = original(knob)
                let tipError = hypot(t[0] - expectedTip[0], t[1] - expectedTip[1])
                let knobError = hypot(k[0] - expectedKnob[0], k[1] - expectedKnob[1])
                results.append(["compute": name, "input": file, "tipErrorPixels": tipError, "knobErrorPixels": knobError,
                                "score": detection.confidence, "seconds": Date().timeIntervalSince(start)])
                XCTAssertLessThan(tipError, 8, "\(name) \(file) tip")
                XCTAssertLessThan(knobError, 8, "\(name) \(file) knob")
            }
        }
        let data = try JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys])
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "Native bat image parity"; attachment.lifetime = .keepAlways; add(attachment)
        print("BAT_NATIVE_PARITY " + String(decoding: data, as: UTF8.self))
    }

}
