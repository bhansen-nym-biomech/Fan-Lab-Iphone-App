// Example integration for the flexible iOS 18 Core ML package.
// Input joint order and output layout are in schema.json / README.md.
import Foundation
import CoreML

enum HittingBatMotion {
    struct Scaler: Decodable {
        let x_mean: [Float]
        let x_std: [Float]
    }

    struct Output {
        // Canonical right-handed field frame, normalized body units.
        let positions: [Float] // [Q,26,3]
        let bases: [Float]     // [Q,26,3,3], raw row-major coefficients
        let batPositions: [Float] // [Q,2,3], Knob then Top
        let batBases: [Float] // [Q,2,3,3]
        let embedding: [Float] // [512]
    }

    enum InputError: Error {
        case invalid(String)
    }

    static func predict(
        compiledModelURL: URL, scalerURL: URL,
        xy: [[[Double]]], valid: [[Bool]], timestamps: [Double],
        queryElapsed: [Double], imageWidth: Int, imageHeight: Int,
        battingSide: String, restoreOriginalSide: Bool = false, oppositeIndices: [Int] = []
    ) throws -> Output {
        let t = xy.count
        let q = queryElapsed.count
        guard (2...2304).contains(t), (1...2304).contains(q),
              valid.count == t, timestamps.count == t,
              imageWidth > 0, imageHeight > 0,
              battingSide == "R" || battingSide == "L" else {
            throw InputError.invalid("shape, dimensions or per-swing side")
        }
        guard zip(timestamps, timestamps.dropFirst()).allSatisfy({ pair in
                  pair.0.isFinite && pair.1.isFinite && pair.1 > pair.0 }),
              queryElapsed.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= timestamps.last! - timestamps[0] + 1e-6 }),
              zip(queryElapsed, queryElapsed.dropFirst()).allSatisfy({ pair in pair.1 > pair.0 }) else {
            throw InputError.invalid("timestamps must increase; query times stay within clip")
        }
        let scaler = try JSONDecoder().decode(Scaler.self, from: Data(contentsOf: scalerURL))
        guard scaler.x_mean.count == 26, scaler.x_std.count == 26,
              scaler.x_mean.allSatisfy({ $0.isFinite }),
              scaler.x_std.allSatisfy({ $0.isFinite && $0 > 0 }) else {
            throw InputError.invalid("scaler channels")
        }
        let aspect = Double(imageWidth) / Double(imageHeight)
        let order = battingSide == "L" ? [1,0,3,2,5,4,7,6,9,8,11,10,12] : Array(0..<13)
        var points = Array(repeating: Array(repeating: [0.0, 0.0], count: 13), count: t)
        var available = Array(repeating: Array(repeating: false, count: 13), count: t)
        for i in 0..<t {
            guard xy[i].count == 13, valid[i].count == 13 else {
                throw InputError.invalid("thirteen points and masks per frame required")
            }
            for j in 0..<13 {
                let source = order[j]
                guard xy[i][source].count == 2 else { throw InputError.invalid("xy pair required") }
                let rawX = xy[i][source][0]
                let rawY = xy[i][source][1]
                if valid[i][source] && rawX.isFinite && rawY.isFinite &&
                   (rawX < 0 || rawX > 1 || rawY < 0 || rawY > 1) {
                    throw InputError.invalid("mark out-of-frame landmarks unavailable")
                }
                let good = valid[i][source] && rawX.isFinite && rawY.isFinite
                available[i][j] = good
                if good {
                    points[i][j] = [(battingSide == "L" ? 1 - rawX : rawX) * aspect, rawY]
                }
            }
        }
        let support = [0,1,6,7,8,9,10,11]
        var scales: [Double] = []
        var origin: [Double]? = nil
        func distance(_ a: [Double], _ b: [Double]) -> Double {
            hypot(a[0] - b[0], a[1] - b[1])
        }
        for i in 0..<t where support.allSatisfy({ available[i][$0] }) {
            let p = points[i]
            let shoulder = [(p[0][0]+p[1][0])/2, (p[0][1]+p[1][1])/2]
            let hip = [(p[6][0]+p[7][0])/2, (p[6][1]+p[7][1])/2]
            if origin == nil { origin = hip }
            let leftLeg = distance(p[6], p[8]) + distance(p[8], p[10])
            let rightLeg = distance(p[7], p[9]) + distance(p[9], p[11])
            scales.append(distance(shoulder, hip) + (leftLeg + rightLeg)/2)
        }
        guard let origin, !scales.isEmpty else {
            throw InputError.invalid("no frame supports 2D torso/leg normalization")
        }
        scales.sort()
        let scale = scales.count % 2 == 1 ? scales[scales.count/2] :
            (scales[scales.count/2-1] + scales[scales.count/2])/2
        guard scale.isFinite && scale > 1e-8 else { throw InputError.invalid("degenerate 2D scale") }

        let modelX = try MLMultiArray(shape: [1, NSNumber(value: t), 39], dataType: .float32)
        let modelTime = try MLMultiArray(shape: [1, NSNumber(value: t)], dataType: .float32)
        let frame = try MLMultiArray(shape: [1, NSNumber(value: t)], dataType: .float32)
        let query = try MLMultiArray(shape: [1, NSNumber(value: q)], dataType: .float32)
        for i in 0..<t {
            modelTime[[0, NSNumber(value: i)]] = NSNumber(value: Float(timestamps[i] - timestamps[0]))
            frame[[0, NSNumber(value: i)]] = 1
            for j in 0..<13 {
                let offset = 2*j
                if available[i][j] {
                    let px = Float((points[i][j][0] - origin[0]) / scale)
                    let py = Float((points[i][j][1] - origin[1]) / scale)
                    modelX[[0, NSNumber(value: i), NSNumber(value: offset)]] =
                        NSNumber(value: (px - scaler.x_mean[offset]) / scaler.x_std[offset])
                    modelX[[0, NSNumber(value: i), NSNumber(value: offset+1)]] =
                        NSNumber(value: (py - scaler.x_mean[offset+1]) / scaler.x_std[offset+1])
                    modelX[[0, NSNumber(value: i), NSNumber(value: 26+j)]] = 1
                } else {
                    modelX[[0, NSNumber(value: i), NSNumber(value: offset)]] = 0
                    modelX[[0, NSNumber(value: i), NSNumber(value: offset+1)]] = 0
                    modelX[[0, NSNumber(value: i), NSNumber(value: 26+j)]] = 0
                }
            }
        }
        for i in 0..<q {
            query[[0, NSNumber(value: i)]] = NSNumber(value: Float(queryElapsed[i]))
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndGPU
        let model = try MLModel(contentsOf: compiledModelURL, configuration: configuration)
        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "x": modelX, "time": modelTime, "frame": frame, "query_time": query
        ])
        let prediction = try model.prediction(from: provider)
        guard let physical = prediction.featureValue(for: "physical_y")?.multiArrayValue,
              let latent = prediction.featureValue(for: "embedding_512")?.multiArrayValue,
              physical.count == q*336, latent.count == 512 else {
            throw InputError.invalid("Core ML output shape")
        }
        var batPositions = [Float](repeating: 0, count: q*6)
        var batBases = [Float](repeating: 0, count: q*18)
        var positions = [Float](repeating: 0, count: q*78)
        var bases = [Float](repeating: 0, count: q*234)
        for i in 0..<q {
            for j in 0..<6 { batPositions[i*6+j] = physical[[0, NSNumber(value:i), NSNumber(value:312+j)]].floatValue }
            for j in 0..<18 { batBases[i*18+j] = physical[[0, NSNumber(value:i), NSNumber(value:318+j)]].floatValue }
            for j in 0..<78 { positions[i*78+j] = physical[[0, NSNumber(value:i), NSNumber(value:j)]].floatValue }
            for j in 0..<234 { bases[i*234+j] = physical[[0, NSNumber(value:i), NSNumber(value:78+j)]].floatValue }
        }
        let embedding = (0..<512).map { latent[[0, NSNumber(value:$0)]].floatValue }
        if restoreOriginalSide && battingSide == "L" {
            guard oppositeIndices.count == 26, Set(oppositeIndices) == Set(0..<26) else {
                throw InputError.invalid("26-joint opposite mapping required for original-side output")
            }
            let originalP = positions, originalB = bases
            let sign: [Float] = [-1,1,1]
            for frameIndex in 0..<q {
                for joint in 0..<26 {
                    let opposite = oppositeIndices[joint]
                    for axis in 0..<3 {
                        positions[frameIndex*78+joint*3+axis] = sign[axis] * originalP[frameIndex*78+opposite*3+axis]
                        for local in 0..<3 {
                            bases[frameIndex*234+joint*9+axis*3+local] = sign[axis] * sign[local] * originalB[frameIndex*234+opposite*9+axis*3+local]
                        }
                    }
                }
                for joint in 0..<2 {
                    for axis in 0..<3 {
                        batPositions[frameIndex*6+joint*3+axis] *= sign[axis]
                        for local in 0..<3 {
                            batBases[frameIndex*18+joint*9+axis*3+local] *= sign[axis] * sign[local]
                        }
                    }
                }
            }
        }
        return Output(positions: positions, bases: bases, batPositions: batPositions, batBases: batBases, embedding: embedding)
    }
}
