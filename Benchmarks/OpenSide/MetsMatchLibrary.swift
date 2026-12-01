import Foundation
import CryptoKit
import simd

struct MetsMatchPlayer {
    let id: String
    let playerID: String
    let name: String
    let side: String
    let motion: BenchmarkMotion
    let peakTime: Double
    let portraitURL: URL?
    let teamLogoURL: URL?
    fileprivate let embeddingNorm: Double
}

struct MetsMatchResult {
    let winner: MetsMatchPlayer
    let percent: Int
    let cosine: Double
    /// Best batting-side reference per player, in decreasing score order.
    let carousel: [MetsMatchPlayer]
}

struct MetsMatchLibrary {
    private let players: [MetsMatchPlayer]

    private struct Catalog: Decodable {
        let version, dimension, checkpointStep: Int
        let scope, checkpointSHA256, teamLogo: String
        let players: [Record]
    }
    private struct Record: Decodable {
        let id, playerID, name, side, motionFile, motionSHA256, portrait: String
        let frames: Int
        let peakTime: Double
    }
    private struct ModelSchema: Decodable {
        struct Checkpoint: Decodable {
            let source_checkpoint_step: Int
            let source_checkpoint_sha256: String
        }
        let checkpoint: Checkpoint
    }

    static func load() throws -> Self {
        guard let root = Bundle.main.resourceURL else { throw BenchmarkFailure("Cannot open the Mets swing library.") }
        return try load(directory: root.appendingPathComponent("MatchLibrary"),
                        schemaURL: root.appendingPathComponent("schema.json"))
    }

    static func load(directory: URL, schemaURL: URL) throws -> Self {
        let catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: directory.appendingPathComponent("library.json")))
        let schema = try JSONDecoder().decode(ModelSchema.self, from: Data(contentsOf: schemaURL))
        guard catalog.version == 1, catalog.dimension == 2048, catalog.scope == "new-york-mets-mlb",
              schema.checkpoint.source_checkpoint_sha256 == catalog.checkpointSHA256,
              schema.checkpoint.source_checkpoint_step == catalog.checkpointStep,
              !catalog.players.isEmpty, Set(catalog.players.map(\.id)).count == catalog.players.count else {
            throw BenchmarkFailure("The Mets swing library is incompatible with this Redshift model.")
        }
        let teamLogo = directory.appendingPathComponent(catalog.teamLogo)
        let players = try catalog.players.map { row -> MetsMatchPlayer in
            guard (2...2304).contains(row.frames), ["R", "L"].contains(row.side),
                  !row.playerID.isEmpty, !row.name.isEmpty, row.peakTime.isFinite,
                  (0...Double(row.frames - 1)/240).contains(row.peakTime) else {
                throw BenchmarkFailure("Invalid reference for \(row.name).")
            }
            let payload = try Data(contentsOf: directory.appendingPathComponent(row.motionFile), options: .mappedIfSafe)
            let count = 2048 + row.frames * 318
            guard payload.count == count * MemoryLayout<Float>.size,
                  SHA256.hash(data: payload).map({ String(format: "%02x", $0) }).joined() == row.motionSHA256 else {
                throw BenchmarkFailure("The swing file for \(row.name) is incomplete.")
            }
            // Asset layout is little-endian Float32: embedding, positions, bases, bat.
            // All supported Apple Silicon and Intel simulator targets are little-endian.
            var values = [Float](repeating: 0, count: count)
            _ = values.withUnsafeMutableBytes { payload.copyBytes(to: $0) }
            let posEnd = 2048 + row.frames * 78
            let basisEnd = posEnd + row.frames * 234
            let replay = SwingReplay(timeSeconds: (0..<row.frames).map { Double($0)/240 },
                                     positions: Array(values[2048..<posEnd]), bases: Array(values[posEnd..<basisEnd]),
                                     batPositions: Array(values[basisEnd...]), embedding: Array(values[..<2048]))
            let motion = try BenchmarkMotion(replay)
            let norm = sqrt(motion.embedding.reduce(0.0) { $0 + Double($1) * Double($1) })
            guard norm > 1e-6 else { throw BenchmarkFailure("Empty swing vector for \(row.name).") }
            return MetsMatchPlayer(id: row.id, playerID: row.playerID, name: row.name, side: row.side,
                                   motion: motion, peakTime: row.peakTime,
                                   portraitURL: directory.appendingPathComponent(row.portrait), teamLogoURL: teamLogo,
                                   embeddingNorm: norm)
        }
        return Self(players: players)
    }

    func match(embedding query: [Float]) throws -> MetsMatchResult {
        guard query.count == 2048, query.allSatisfy(\.isFinite) else {
            throw BenchmarkFailure("The reconstructed swing has an invalid match vector.")
        }
        let norm = sqrt(query.reduce(0.0) { $0 + Double($1) * Double($1) })
        guard norm > 1e-6 else { throw BenchmarkFailure("The reconstructed swing has an empty match vector.") }
        var scores: [(player: MetsMatchPlayer, cosine: Double)] = []
        for player in players {
            let reference = player.motion.embedding
            var dot = 0.0
            for index in query.indices { dot += Double(query[index]) * Double(reference[index]) }
            let cosine = min(1.0, max(-1.0, dot / (norm * player.embeddingNorm)))
            scores.append((player: player, cosine: cosine))
        }
        scores.sort { a, b in a.cosine == b.cosine ? a.player.id < b.player.id : a.cosine > b.cosine }
        guard let best = scores.first else { throw BenchmarkFailure("The Mets swing library has no eligible hitters.") }
        var seen = Set<String>()
        let reel = scores.compactMap { seen.insert($0.player.playerID).inserted ? $0.player : nil }
        return MetsMatchResult(winner: best.player, percent: Int((100 * best.cosine).rounded()),
                               cosine: best.cosine, carousel: reel)
    }

    /// Same 120-Hz resampling, 20-ms Gaussian and central difference as the deck comparison.
    /// A camera clip has no annotated active window, so use its full reconstructed duration.
    static func peakBatTime(_ motion: BenchmarkMotion) -> Double {
        let count = motion.time_seconds.count
        guard count >= 5 else { return motion.time_seconds[count/2] }
        let samples: [SIMD3<Double>] = stride(from: 0, to: count, by: 2).map { frame in
            let start = frame * 6 + 3
            return SIMD3(Double(motion.bat_positions[start]), Double(motion.bat_positions[start+1]),
                         Double(motion.bat_positions[start+2]))
        }
        let radius = 10
        let weights = (-radius...radius).map { exp(-0.5 * pow(Double($0) / 2.4, 2)) }
        let total = weights.reduce(0, +)
        let smooth = samples.indices.map { i -> SIMD3<Double> in
            var value = SIMD3<Double>.zero
            for offset in -radius...radius {
                value += samples[min(samples.count-1, max(0, i+offset))] * weights[offset+radius]
            }
            return value / total
        }
        var peak = 0
        var largest = -Double.infinity
        for i in smooth.indices {
            let before = max(0, i-1), after = min(smooth.count-1, i+1)
            let derivative = (smooth[after] - smooth[before]) / Double(after - before)
            let speedSquared = simd_length_squared(derivative)
            if speedSquared > largest { largest = speedSquared; peak = i }
        }
        return motion.time_seconds[2 * peak]
    }
}
