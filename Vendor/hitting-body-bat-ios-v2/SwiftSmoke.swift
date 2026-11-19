// Local macOS smoke harness for HittingBatMotion.swift; included runnable macOS example.
// Compile with that file and pass compiled model, scaler, fixture and output paths.
import Foundation

@main struct SwiftSmoke {
    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 5 else { fatalError("model scaler fixture output") }
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: args[3]))) as! [String: Any]
        let video = raw["video"] as! [String: Any]
        let xyRaw = raw["xy"] as! [[[Any]]]
        let xy = xyRaw.map { frame in frame.map { point in
            point.map { $0 is NSNull ? Double.nan : ($0 as! NSNumber).doubleValue }
        } }
        let schemaURL = URL(fileURLWithPath: args[2]).deletingLastPathComponent().appendingPathComponent("schema.json")
        let schema = try JSONSerialization.jsonObject(with: Data(contentsOf: schemaURL)) as! [String: Any]
        let outputSchema = schema["output"] as! [String: Any]
        let output = try HittingBatMotion.predict(
            compiledModelURL: URL(fileURLWithPath: args[1]),
            scalerURL: URL(fileURLWithPath: args[2]),
            xy: xy,
            valid: raw["valid"] as! [[Bool]],
            timestamps: raw["time_seconds"] as! [Double],
            queryElapsed: raw["query_time_seconds"] as! [Double],
            imageWidth: (video["width"] as! NSNumber).intValue,
            imageHeight: (video["height"] as! NSNumber).intValue,
            battingSide: raw["batting_side"] as! String,
            restoreOriginalSide: raw["restore_original_side"] as? Bool ?? false,
            oppositeIndices: outputSchema["opposite_indices"] as! [Int]
        )
        let result: [String: Any] = [
            "positions": output.positions,
            "bases": output.bases,
            "embedding": output.embedding,
            "bat_positions": output.batPositions,
            "bat_bases": output.batBases,
        ]
        let bytes = try JSONSerialization.data(withJSONObject: result)
        try bytes.write(to: URL(fileURLWithPath: args[4]))
        print("Swift Core ML output: \(output.positions.count/78) frames")
    }
}
