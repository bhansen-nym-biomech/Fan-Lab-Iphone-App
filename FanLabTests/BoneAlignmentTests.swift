import XCTest
import simd
@testable import FanLab

@MainActor final class BoneAlignmentTests: XCTestCase {
    struct Reference: Decodable {
        struct Case: Decodable {
            let name: String; let mesh: String; let native: Bool
            let pointsField: [[Float]]; let rawBasis: [Float]
            let beforeDegrees: Double; let expectedRotationColumnMajor: [Float]
            let expectedTransformRowMajor: [[Float]]; let localAxis: [Float]
            let proximalIndex: Int; let distalIndex: Int
        }
        let cases: [Case]
    }
    private func cases() throws -> [Reference.Case] {
        guard let file = Bundle(for: Self.self).url(forResource: "bone-alignment-reference", withExtension: "json") else {
            throw XCTSkip("Optional private pose reference is not included in the public repository.")
        }
        return try JSONDecoder().decode(Reference.self, from: Data(contentsOf: file)).cases
    }
    private func rotation(_ matrix: simd_float4x4) -> simd_float3x3 {
        simd_float3x3(columns: (simd_normalize(SIMD3(matrix.columns.0.x,matrix.columns.0.y,matrix.columns.0.z)),simd_normalize(SIMD3(matrix.columns.1.x,matrix.columns.1.y,matrix.columns.1.z)),simd_normalize(SIMD3(matrix.columns.2.x,matrix.columns.2.y,matrix.columns.2.z))))
    }
    func testRealInferredCasesMatchIndependentMinimalSwingWithoutChangingScaleOrPosition() throws {
        for item in try cases().filter({ !$0.native }) {
            let points = item.pointsField.map { MotionSkeleton.scenePoint(SIMD3($0[0],$0[1],$0[2])) }
            let part = try XCTUnwrap(KinaTraxDisplayPose.parts.first { $0.mesh == item.mesh })
            let before = try XCTUnwrap(KinaTraxDisplayPose.transform(part: part,points:points,basis:item.rawBasis))
            let after = try XCTUnwrap(KinaTraxDisplayPose.transform(part: part,points:points,basis:item.rawBasis,alignInferredBones:true))
            let r = rotation(after)
            for c in 0..<3 { for row in 0..<3 { XCTAssertEqual(r[c][row],item.expectedRotationColumnMajor[c*3+row],accuracy:0.00001,item.name) } }
            XCTAssertEqual(after.columns.3,before.columns.3)
            for c in 0..<3 { XCTAssertEqual(simd_length(after[c]),simd_length(before[c]),accuracy:0.000001) }
            for c in 0..<4 { for row in 0..<4 { XCTAssertEqual(after[c][row],item.expectedTransformRowMajor[row][c],accuracy:0.000001,item.name) } }
            let axis = try XCTUnwrap(KinaTraxDisplayPose.longitudinalAxis(mesh: item.mesh))
            XCTAssertLessThan(simd_length(axis-SIMD3(item.localAxis[0],item.localAxis[1],item.localAxis[2])),0.000001)
            XCTAssertEqual(part.joint,item.proximalIndex); XCTAssertEqual(part.distal,item.distalIndex)
            XCTAssertGreaterThan(simd_dot(simd_normalize(r*axis),simd_normalize(points[part.distal]-points[part.joint])),0.999999)
            XCTAssertGreaterThan(item.beforeDegrees,25)
            XCTAssertEqual(after,try XCTUnwrap(KinaTraxDisplayPose.transform(part:part,points:points,basis:item.rawBasis,alignInferredBones:true)))
        }
    }
    func testNativeReferencePosesAndUnsupportedMeshesStayExactlyUnchanged() throws {
        for item in try cases().filter({ $0.native }) {
            let points = item.pointsField.map { MotionSkeleton.scenePoint(SIMD3($0[0],$0[1],$0[2])) }
            let part = try XCTUnwrap(KinaTraxDisplayPose.parts.first { $0.mesh == item.mesh })
            let after = try XCTUnwrap(KinaTraxDisplayPose.transform(part:part,points:points,basis:item.rawBasis,alignInferredBones:true))
            for c in 0..<4 { for row in 0..<4 { XCTAssertEqual(after[c][row],item.expectedTransformRowMajor[row][c],accuracy:0.000001,item.name) } }
            let axis = try XCTUnwrap(KinaTraxDisplayPose.longitudinalAxis(mesh:item.mesh))
            XCTAssertLessThan(simd_length(axis-SIMD3(item.localAxis[0],item.localAxis[1],item.localAxis[2])),0.000001)
            XCTAssertEqual(part.joint,item.proximalIndex); XCTAssertEqual(part.distal,item.distalIndex)
            XCTAssertLessThan(item.beforeDegrees,0.1)
            XCTAssertEqual(KinaTraxDisplayPose.transform(part:part,points:points,basis:item.rawBasis),KinaTraxDisplayPose.transform(part:part,points:points,basis:item.rawBasis,alignInferredBones:true),item.name)
        }
        for mesh in ["Head","RightWrist","LeftWrist","RightAnkle","LeftAnkle","Hips","JointSpine","JointLeftThigh","JointRightThigh"] {
            XCTAssertNil(KinaTraxDisplayPose.longitudinalAxis(mesh:mesh))
        }
    }
    func testGimbalAntiparallelAndInvalidDirectionsRemainDeterministic() throws {
        for raw: [Float] in [[1,0,0,0,1,0,0,0,1],[0,0,1,0,1,0,-1,0,0],[0,0,-1,0,1,0,1,0,0]] {
            let r = try XCTUnwrap(KinaTraxDisplayPose.sourceDisplayRotation(raw))
            let u = SIMD3<Float>(0,0,1), axis = r*u
            let opposite = try XCTUnwrap(KinaTraxDisplayPose.alignLongitudinalAxis(r,localAxis:u,direction:-axis))
            XCTAssertLessThan(simd_length(opposite*u+axis),0.000001)
            XCTAssertLessThan(simd_length(opposite.columns.0-r.columns.0),0.000001)
            XCTAssertEqual(simd_determinant(opposite),1,accuracy:0.000001)
            XCTAssertEqual(opposite,KinaTraxDisplayPose.alignLongitudinalAxis(r,localAxis:u,direction:-axis))
            XCTAssertEqual(r,KinaTraxDisplayPose.alignLongitudinalAxis(r,localAxis:u,direction:axis))
            let near = simd_normalize(-axis+r.columns.0*0.00001)
            let corrected = try XCTUnwrap(KinaTraxDisplayPose.alignLongitudinalAxis(r,localAxis:u,direction:near))
            XCTAssertLessThan(simd_length(corrected*u-near),0.000001)
        }
        XCTAssertNil(KinaTraxDisplayPose.alignLongitudinalAxis(matrix_identity_float3x3,localAxis:SIMD3(0,0,1),direction:.zero))
        XCTAssertNil(KinaTraxDisplayPose.alignLongitudinalAxis(matrix_identity_float3x3,localAxis:.zero,direction:SIMD3(0,0,1)))
        XCTAssertNil(KinaTraxDisplayPose.alignLongitudinalAxis(matrix_identity_float3x3,localAxis:SIMD3(0,0,1),direction:SIMD3(.nan,0,1)))
    }
}
