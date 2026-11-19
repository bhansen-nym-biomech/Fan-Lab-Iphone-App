import XCTest
import CryptoKit
import simd
@testable import FanLab

@MainActor final class KinaTraxDisplayTests: XCTestCase {
    func testGenuineSourceGeometryAndEighteenAnimatedMeshes() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "KinaTraxDisplay", withExtension: "bin"))
        let digest = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(digest, "29a1d0bf10e5b25645f4d2992b735c2427ac2e95ca304d87ba3e302d28b8fe30")
        let display = try KinaTraxDisplay()
        XCTAssertEqual(display.root.childNodes.count, 18)
        let names = Set(display.root.childNodes.compactMap(\.name))
        XCTAssertTrue(names.contains("RightShin2")); XCTAssertTrue(names.contains("LeftForeArm"))
        XCTAssertTrue(Set(KinaTraxDisplayPose.hiddenSourceMeshes).isDisjoint(with: names))
        let geometries = try KinaTraxDisplay.geometries()
        XCTAssertEqual(geometries["Head"]?.sources(for: .vertex).first?.vectorCount, 54299)
        XCTAssertEqual(geometries["Spine"]?.sources(for: .vertex).first?.vectorCount, 71124)
    }
    func testDisplayConversionMatchesIndependentOriginalThreeJS() throws {
        guard let url = Bundle(for: Self.self).url(forResource: "kinatrax-display-reference", withExtension: "json") else {
            throw XCTSkip("Optional private pose reference is not included in the public repository.")
        }
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let cases = try XCTUnwrap(fixture["cases"] as? [[String: Any]])
        for item in cases {
            let raw = try XCTUnwrap(item["raw"] as? [Double]).map(Float.init)
            let expected = try XCTUnwrap(item["rotationColumnMajor"] as? [Double])
            let actual = try XCTUnwrap(KinaTraxDisplayPose.sourceDisplayRotation(raw))
            for col in 0..<3 { for row in 0..<3 { XCTAssertEqual(actual[col][row], Float(expected[col * 4 + row]), accuracy: 0.00001) } }
            XCTAssertEqual(simd_determinant(actual), 1, accuracy: 0.00001)
        }
    }
    func testWorldConversionPreservesLocalMeshAxesAndSourcePlacement() throws {
        let part = try XCTUnwrap(KinaTraxDisplayPose.parts.first)
        var points = Array(repeating: SIMD3<Float>.zero, count: 26)
        points[part.joint] = SIMD3(0, 0, 0); points[part.distal] = SIMD3(0, 3, 0)
        let actual = try XCTUnwrap(KinaTraxDisplayPose.transform(part: part, points: points, basis: [1,0,0,0,1,0,0,0,1]))
        XCTAssertEqual(actual.columns.0, SIMD4(1,0,0,0))
        XCTAssertEqual(actual.columns.1, SIMD4(0,0,-1,0))
        XCTAssertEqual(actual.columns.2, SIMD4(0,1,0,0))
        XCTAssertEqual(actual.columns.3, SIMD4(0,1.5,0,1))
        XCTAssertNil(KinaTraxDisplayPose.sourceDisplayRotation(Array(repeating: 0, count: 9)))
        XCTAssertNil(KinaTraxDisplayPose.transform(part: part, points: Array(repeating: .zero, count: 26), basis: [1,0,0,0,1,0,0,0,1]))
    }

    func testFixedPelvisAndDynamicBonesScaleTogetherWithBodyCoordinates() throws {
        let original = sizingFrame(span: 1.4470078)
        let sizing = try XCTUnwrap(KinaTraxDisplayPose.sizing(positions: original.flatMap { [$0.x, $0.y, $0.z] }))
        XCTAssertEqual(sizing.fixedPartFactor, 1, accuracy: 0.00001)
        let factor: Float = 0.4
        let reduced = original.map { $0 * factor }
        let reducedSizing = try XCTUnwrap(KinaTraxDisplayPose.sizing(positions: reduced.flatMap { [$0.x, $0.y, $0.z] }))
        for name in ["JointSpine", "JointLeftThigh", "JointRightThigh", "LeftThigh"] {
            let part = try XCTUnwrap(KinaTraxDisplayPose.parts.first { $0.mesh == name })
            let first = try XCTUnwrap(KinaTraxDisplayPose.transform(part: part, points: original, basis: [1,0,0,0,1,0,0,0,1], sizing: sizing))
            let second = try XCTUnwrap(KinaTraxDisplayPose.transform(part: part, points: reduced, basis: [1,0,0,0,1,0,0,0,1], sizing: reducedSizing))
            for column in 0..<4 { for row in 0..<3 { XCTAssertEqual(second[column][row], first[column][row] * factor, accuracy: 0.00001, name) } }
        }
    }

    func testStructuralHipsNoiseFloorScalesWithBodyWithoutChangingPoints() throws {
        let part = try XCTUnwrap(KinaTraxDisplayPose.parts.first { $0.mesh == "Hips" })
        for bodyScale: Float in [0.4, 1, 2.5] {
            var points = sizingFrame(span: bodyScale)
            let sizing = KinaTraxDisplayPose.Sizing(bodySpan: bodyScale)
            points[0] = .zero; points[1] = SIMD3(0.00724 * bodyScale, 0, 0)
            let saved = points
            XCTAssertNil(KinaTraxDisplayPose.transform(part: part, points: points, basis: [1,0,0,0,1,0,0,0,1], sizing: sizing))
            XCTAssertEqual(points, saved)
            points[1] = SIMD3(0.011 * bodyScale, 0, 0)
            XCTAssertNotNil(KinaTraxDisplayPose.transform(part: part, points: points, basis: [1,0,0,0,1,0,0,0,1], sizing: sizing))
        }
    }

    func testClipSizingUsesStableMedianAndRejectsDegenerateInput() throws {
        let positions = [1.0, 9.0, 1.0].flatMap { span in sizingFrame(span: Float(span)).flatMap { [$0.x, $0.y, $0.z] } }
        XCTAssertEqual(try XCTUnwrap(KinaTraxDisplayPose.sizing(positions: positions)).bodySpan, 1, accuracy: 0.00001)
        XCTAssertNil(KinaTraxDisplayPose.sizing(positions: []))
        XCTAssertNil(KinaTraxDisplayPose.sizing(positions: Array(repeating: 0, count: 78)))
        XCTAssertNil(KinaTraxDisplayPose.sizing(positions: Array(repeating: .nan, count: 78)))
    }

    private func sizingFrame(span: Float) -> [SIMD3<Float>] {
        var points = Array(repeating: SIMD3<Float>.zero, count: 26)
        points[1] = SIMD3(0, 0.1, 0); points[2] = SIMD3(0, 0.2, 0)
        for (shoulder, helper, hip, knee, ankle, side) in [(7, 16, 17, 18, 19, Float(-1)), (12, 21, 22, 23, 24, Float(1))] {
            points[shoulder] = SIMD3(side * 0.1, 0.4, 0)
            points[helper] = .zero; points[hip] = SIMD3(side * 0.1, 0, 0)
            points[knee] = SIMD3(side * 0.1, -0.3, 0); points[ankle] = SIMD3(side * 0.1, -0.6, 0)
        }
        return points.map { $0 * span }
    }
}
