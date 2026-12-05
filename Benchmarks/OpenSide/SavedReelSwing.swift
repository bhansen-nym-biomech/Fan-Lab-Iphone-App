import CryptoKit
import Foundation
import QuartzCore

enum SavedReelSwing {
    private struct Receipt: Decodable {
        let packageRelease: String
        let source: String
        let mode: String
        let replayBattingSide: String
        let outputPoses: Int
        let frameCount: Int
        let runID: UUID?
        let motionSHA256: String?
    }

    static var directory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("OpenSide")
    }

    static var isAvailable: Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent("latest-motion.json").path)
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func load(release: String) throws -> (BenchmarkCompletion, SwingInputMode) {
        let stored = directory.appendingPathComponent("last-success.json")
        // Builds 1–8 kept the most recent receipt and its motion under these names.
        let url = FileManager.default.fileExists(atPath: stored.path) ? stored : directory.appendingPathComponent("latest.json")
        let receipt = try JSONDecoder().decode(Receipt.self, from: Data(contentsOf: url))
        let data = try Data(contentsOf: directory.appendingPathComponent("latest-motion.json"))
        guard receipt.packageRelease == release, ["R","L"].contains(receipt.replayBattingSide),
              receipt.motionSHA256 == nil || receipt.motionSHA256 == digest(data) else {
            throw BenchmarkFailure("The saved swing is from a different reconstruction. Run the clip again to match it.")
        }
        let motion = try JSONDecoder().decode(BenchmarkMotion.self, from: data)
        guard motion.time_seconds.count == receipt.outputPoses else {
            throw BenchmarkFailure("The saved swing is incomplete. Run the clip again to match it.")
        }
        let result = BenchmarkCompletion(motion: motion, origin: CACurrentMediaTime(), metrics: [:],
                                         frameCount: receipt.frameCount, mode: receipt.mode, warmth: "saved-reconstruction",
                                         source: receipt.source, battingSide: receipt.replayBattingSide,
                                         capturedNickname: receipt.runID.flatMap { SwingLibrary.capturedNickname(for: $0) })
        return (result, receipt.mode == "live-camera-end-of-input" ? .camera : .filmRoom)
    }
}
