import XCTest
import SceneKit
@testable import FanLab

final class BodyBatMotionTests: XCTestCase {
    private let names = ["right","left","missing-limb","missing-tip","short","long"]
    private func url(_ name: String, _ ext: String = "json") throws -> URL {
        try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: ext, subdirectory: "body-bat-v2-fixtures"))
    }
    private func input(_ name: String = "right") throws -> MotionInput {
        try JSONDecoder().decode(MotionInput.self, from: Data(contentsOf: url(name + "-input")))
    }
    private func floats(_ name: String) throws -> [Float] {
        try Data(contentsOf: url(name,"f32")).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }
    private func scaler() throws -> MotionScaler {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "scaler", withExtension: "json", subdirectory: "body-bat-v2"))
        return try JSONDecoder().decode(MotionScaler.self, from: Data(contentsOf: url))
    }
    private func close(_ a: [Float], _ b: [Float], _ tolerance: Float = 0.00001, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.count,b.count,file:file,line:line)
        XCTAssertTrue(a.allSatisfy(\.isFinite),file:file,line:line)
        XCTAssertLessThanOrEqual(zip(a,b).map { abs($0-$1) }.max() ?? 0,tolerance,file:file,line:line)
    }
    func testPreparationMatchesVendorPythonAllSixFixtures() throws {
        struct Ref: Decodable { let time: [Float]; let origin: [Double]; let scale: Double }
        for name in names {
            let sample = try input(name), s = try scaler()
            let p = try MotionPreparation.prepare(sample,scaler:s,pointCount:13)
            let ref = try JSONDecoder().decode(Ref.self,from:Data(contentsOf:url(name+"-preparation")))
            close(p.x,try floats(name+"-x"),0.000002)
            XCTAssertEqual(p.time,ref.time); XCTAssertEqual(p.frame,Array(repeating:1,count:sample.xy.count))
            XCTAssertEqual(p.origin[0],ref.origin[0],accuracy:1e-12)
            XCTAssertEqual(p.origin[1],ref.origin[1],accuracy:1e-12)
            XCTAssertEqual(p.scale,ref.scale,accuracy:1e-12)
        }
    }
    func testAllSixCoreMLFixturesAndRestoration() async throws {
        var firstLoad: Double?
        for name in names {
            let sample = try input(name)
            let result = try await BodyBatMotionEngine.shared.predict(sample)
            let data = try XCTUnwrap(result.bodyBat)
            let expected = try floats(name+"-physical")
            close(data.canonicalPhysical,expected,0.001)
            close(result.embedding,try floats(name+"-embedding"),0.001)
            XCTAssertEqual(result.modelVersion,"hitting-body-bat-ios-v2")
            XCTAssertEqual(data.checkpointStep,199624)
            let observedDuration = sample.timestamps.last! - sample.timestamps[0]
            XCTAssertEqual(result.times,sample.queryElapsed.map { min($0,observedDuration) })
            XCTAssertEqual(result.sourceTimeOrigin,sample.timestamps[0])
            XCTAssertEqual(data.observedTimestamps,sample.timestamps)
            if let firstLoad { XCTAssertEqual(result.modelLoadSeconds,firstLoad) } else { firstLoad=result.modelLoadSeconds }
            let mirror: [Float] = sample.side == .left ? [-1,1,1] : [1,1,1]
            for q in sample.queryElapsed.indices {
                for j in 0..<26 {
                    let source = sample.side == .left ? MotionContract.opposite[j] : j
                    for a in 0..<3 {
                        XCTAssertEqual(result.positions[q*78+j*3+a],expected[q*336+source*3+a]*mirror[a],accuracy:0.001)
                        for b in 0..<3 {
                            XCTAssertEqual(result.bases[q*234+j*9+a*3+b],expected[q*336+78+source*9+a*3+b]*mirror[a]*mirror[b],accuracy:0.001)
                        }
                    }
                }
                for j in 0..<2 { for a in 0..<3 {
                    XCTAssertEqual(data.batPositions[q*6+j*3+a],expected[q*336+312+j*3+a]*mirror[a],accuracy:0.001)
                    for b in 0..<3 {
                        XCTAssertEqual(data.batBases[q*18+j*9+a*3+b],expected[q*336+318+j*9+a*3+b]*mirror[a]*mirror[b],accuracy:0.001)
                    }
                } }
            }
            if name == "missing-tip" {
                XCTAssertTrue(data.canonicalAvailability.allSatisfy { !$0[12] })
                XCTAssertEqual(result.displayBatTrack?.frames.filter { $0.tip != nil }.count,result.times.count)
            }
            let saved = try JSONDecoder().decode(ReconstructedMotion.self,from:JSONEncoder().encode(result))
            XCTAssertEqual(saved.bodyBat?.canonicalPhysical,data.canonicalPhysical)
            XCTAssertEqual(saved.bodyBat?.batBases,data.batBases)
            XCTAssertEqual(saved.modelVersion,result.modelVersion)
        }
    }
    func testTipPTSJoinMasksAndKnobIndependence() throws {
        let sample = try input()
        var pose = sample.fixturePose()
        let times = pose.frames.map(\.time)
        let tip = BatPoint(x:0.25,y:0.35,confidence:0.9)
        pose.batDetections = [
            BatDetection(time:times[0],tip:tip,knob:nil,confidence:0.9),
            BatDetection(time:times[2],tip:tip,knob:nil,confidence:0.1),
            BatDetection(time:times[3]+0.001,tip:tip,knob:nil,confidence:0.9),
            BatDetection(time:times[4],tip:BatPoint(x:1.1,y:0.4,confidence:0.9),knob:nil,confidence:0.9),
            BatDetection(time:times[5],tip:tip,knob:nil,confidence:0.9),
            BatDetection(time:times[5],tip:tip,knob:nil,confidence:0.9)]
        let result = try MotionInput.bodyBat(pose:pose,side:.left)
        XCTAssertEqual(result.timestamps,times)
        XCTAssertTrue(result.valid[0][12]); XCTAssertEqual(result.xy[0][12],[0.25,0.35])
        for i in 1...6 { XCTAssertFalse(result.valid[i][12]); XCTAssertEqual(result.xy[i][12],[nil,nil]) }
        let p = try MotionPreparation.prepare(result,scaler:scaler(),pointCount:13)
        for i in 1...6 { XCTAssertEqual(p.x[i*39+24],0); XCTAssertEqual(p.x[i*39+25],0); XCTAssertEqual(p.x[i*39+38],0); XCTAssertEqual(p.frame[i],1) }
        pose.batDetections=nil
        let missing = try MotionInput.bodyBat(pose:pose,side:.right)
        XCTAssertTrue(missing.valid.allSatisfy { !$0[12] })
        XCTAssertNoThrow(try MotionPreparation.prepare(missing,scaler:scaler(),pointCount:13))
    }
    func testTipDoesNotChangeNormalizationAndInvalidTimingRejected() throws {
        var sample = try input(), s = try scaler()
        let original = try MotionPreparation.prepare(sample,scaler:s,pointCount:13)
        for i in sample.xy.indices { sample.xy[i][12]=[0.999,0.001] }
        let changed = try MotionPreparation.prepare(sample,scaler:s,pointCount:13)
        XCTAssertEqual(original.origin,changed.origin); XCTAssertEqual(original.scale,changed.scale)
        sample.timestamps[1]=sample.timestamps[0]
        XCTAssertThrowsError(try MotionPreparation.prepare(sample,scaler:s,pointCount:13))
        sample=try input(); sample.queryElapsed=[-0.1]
        XCTAssertThrowsError(try MotionPreparation.prepare(sample,scaler:s,pointCount:13))
        sample=try input(); sample.queryElapsed=[100]
        XCTAssertThrowsError(try MotionPreparation.prepare(sample,scaler:s,pointCount:13))
        sample=try input(); sample.xy=Array(repeating:sample.xy[0],count:2305)
        XCTAssertThrowsError(try MotionPreparation.prepare(sample,scaler:s,pointCount:13))
        sample=try input(); s=MotionScaler(x_mean:Array(repeating:0,count:24),x_std:Array(repeating:1,count:24))
        XCTAssertThrowsError(try MotionPreparation.prepare(sample,scaler:s,pointCount:13))
    }
    func testOldSaveDecodesWithoutNewFieldsOrMislabeling() throws {
        let old = ReconstructedMotion(times:[0],positions:Array(repeating:0,count:78),bases:Array(repeating:0,count:234),embedding:[],battingSide:.left,inferenceSeconds:0.1,modelLoadSeconds:0.2,preparationSeconds:0.01)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with:JSONEncoder().encode(old)) as? [String:Any])
        for key in ["bodyBat","modelVersion","sourceTimeOrigin","modelLoadSeconds","preparationSeconds","totalProcessingSeconds"] { json.removeValue(forKey:key) }
        let decoded = try JSONDecoder().decode(ReconstructedMotion.self,from:JSONSerialization.data(withJSONObject:json))
        XCTAssertNil(decoded.bodyBat); XCTAssertEqual(decoded.modelVersion,"hitting-ios-handoff-v1")
        XCTAssertEqual(decoded.sourceTimeOrigin,0); XCTAssertEqual(decoded.positions,old.positions)
    }
    @MainActor func testBatMeshUsesInterpolatedEndpointsAndCurrentLength() throws {
        let track = BatTrack(raw:[],frames:[Bat3DFrame(time:0,tip:SIMD3(0,0,1),knob:SIMD3(0,0,0),status:"Estimate"),Bat3DFrame(time:1,tip:SIMD3(2,0,3),knob:SIMD3(2,0,0),status:"Estimate")],length:nil,fitRMSE:nil,note:"")
        let scene = BatScene(track:track,bodyHeight:1,interpolate:true)
        let node = try XCTUnwrap(scene.root.childNodes.first { $0.geometry is SCNCone })
        let cone = try XCTUnwrap(node.geometry as? SCNCone)
        scene.render(at:0.25)
        XCTAssertEqual(cone.height,1.5,accuracy:1e-6)
        let tip=node.simdConvertPosition(SIMD3(0,Float(cone.height)/2,0),to:scene.root)
        let knob=node.simdConvertPosition(SIMD3(0,-Float(cone.height)/2,0),to:scene.root)
        close([tip.x,tip.y,tip.z],[0.5,1.5,0]);close([knob.x,knob.y,knob.z],[0.5,0,0])
        XCTAssertEqual(node.childNodes.first?.position.y,-0.75)
        scene.render(at:1);XCTAssertEqual(cone.height,3,accuracy:1e-6)
        let oblique = BatTrack(raw:[],frames:[
            Bat3DFrame(time:0,tip:SIMD3(1,2,3),knob:SIMD3(-1,0,0),status:"Estimate"),
            Bat3DFrame(time:1,tip:SIMD3(3,4,1),knob:SIMD3(1,-2,0),status:"Estimate")],length:nil,fitRMSE:nil,note:"")
        let rotated = BatScene(track:oblique,bodyHeight:1,interpolate:true)
        rotated.render(at:0.5)
        let obliqueNode = try XCTUnwrap(rotated.root.childNodes.first { $0.geometry is SCNCone })
        let height = Float(try XCTUnwrap(obliqueNode.geometry as? SCNCone).height)
        let actualTip = obliqueNode.simdConvertPosition(SIMD3(0,height/2,0),to:rotated.root)
        let actualKnob = obliqueNode.simdConvertPosition(SIMD3(0,-height/2,0),to:rotated.root)
        close([actualTip.x,actualTip.y,actualTip.z],[2,2,-3])
        close([actualKnob.x,actualKnob.y,actualKnob.z],[0,0,1])
    }
}
