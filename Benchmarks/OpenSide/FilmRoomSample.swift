import Foundation

struct FilmRoomSample: Codable, Identifiable, Hashable {
    let id: String
    let title: String
    let source: String
    let file: String
    let side: String
    let frames: Int
    let frameCount: Int
    let startFrame: Int
    let fps: Double
    let durationSeconds: Double
    let sha256: String

    private enum CodingKeys: String, CodingKey {
        case id, title, file, side, frames, frameCount, startFrame, fps, durationSeconds, sha256
        case source = "group"
    }

    var handedness: String { side == "L" ? "Left-handed" : "Right-handed" }
    var url: URL {
        Bundle.main.resourceURL!.appendingPathComponent("FilmRoomSamples").appendingPathComponent(file)
    }

    static func load() throws -> [Self] {
        guard let manifest = Bundle.main.url(forResource: "Samples", withExtension: "json", subdirectory: "FilmRoomSamples") else { return [] }
        let samples = try JSONDecoder().decode([Self].self, from: Data(contentsOf: manifest))
        guard Set(samples.map(\.id)).count == samples.count else { throw BenchmarkFailure("Duplicate Film Room sample ID") }
        for sample in samples {
            guard !sample.file.isEmpty, sample.file == (sample.file as NSString).lastPathComponent,
                  ![".", ".."].contains(sample.file), ["R","L"].contains(sample.side),
                  sample.startFrame == 0, sample.frameCount >= 2, sample.frames >= 2,
                  sample.fps > 0, sample.durationSeconds > 0, FileManager.default.fileExists(atPath: sample.url.path) else {
                throw BenchmarkFailure("Invalid or missing Film Room clip: \(sample.title)")
            }
        }
        return samples
    }
}
