import Combine
import Foundation

enum HitterHandedness: String, Codable, CaseIterable {
    case left = "L", right = "R", switchHitter = "S"

    var title: String {
        switch self {
        case .left: "Left"
        case .right: "Right"
        case .switchHitter: "Switch"
        }
    }
}

struct ChallengeParticipant: Codable, Equatable, Identifiable {
    let id: UUID
    let name: String
    var handedness: HitterHandedness?
    var lastSwitchSide: String?

    func cameraSide(fallback: String) -> String {
        switch handedness {
        case .left: "L"
        case .right: "R"
        case .switchHitter: lastSwitchSide ?? fallback
        case nil: fallback
        }
    }
}

struct ChallengeAttempt: Codable, Equatable {
    let swingID: UUID
    let participantID: UUID
    let referenceID: String
    let versionID: String
    let cosine: Double
    let closestReferenceID: String
    let closestCosine: Double
    // Older attempts and on-phone rounds have no competition entry.
    var enteredCompetition: Bool? = nil
    // A v2 leaderboard combines both batting sides for one Met. Earlier results have no global entry.
    var globalBoardPlayerID: String? = nil

    var percent: Int { Int((100 * cosine).rounded()) }

    fileprivate var valid: Bool {
        !referenceID.isEmpty && !closestReferenceID.isEmpty && !versionID.isEmpty &&
        (-1...1).contains(cosine) && (-1...1).contains(closestCosine) && cosine <= closestCosine
    }
}

struct ChallengeStanding: Identifiable {
    var id: UUID { participant.id }
    let rank: Int
    let participant: ChallengeParticipant
    let best: ChallengeAttempt
}

@MainActor
final class FavoriteMetStandings: ObservableObject {
    private struct Snapshot: Codable {
        var schemaVersion = 1
        var participants: [ChallengeParticipant] = []
        var currentID: UUID?
        var attempts: [ChallengeAttempt] = []

        func validate() throws {
            let ids = Set(participants.map(\.id))
            guard schemaVersion == 1, ids.count == participants.count,
                  currentID.map(ids.contains) ?? true,
                  participants.allSatisfy({ !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
                  Set(attempts.map(\.swingID)).count == attempts.count,
                  attempts.allSatisfy({ $0.valid && ids.contains($0.participantID) }) else {
                throw BenchmarkFailure("The saved leaderboard could not be read.")
            }
        }
    }

    private let fileURL: URL
    private let deviceLocalDirectory: Bool
    @Published private var snapshot = Snapshot()
    @Published private(set) var storageError: String?

    var participants: [ChallengeParticipant] { snapshot.participants }
    var currentParticipant: ChallengeParticipant? { participants.first { $0.id == snapshot.currentID } }

    init(fileURL: URL? = nil) {
        deviceLocalDirectory = fileURL == nil
        self.fileURL = fileURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FavoriteMet", isDirectory: true).appendingPathComponent("standings.json")
        do {
            let saved = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: self.fileURL))
            try saved.validate()
            snapshot = saved
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // First launch has no local scores.
        } catch {
            // Preserve an unreadable or future-version file. Never replace it with an empty board.
            storageError = "The saved leaderboard could not be opened."
        }
    }

    @discardableResult
    func select(name: String, handedness: HitterHandedness? = nil) throws -> ChallengeParticipant {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw BenchmarkFailure("Enter a nickname to take a turn.") }
        var next = snapshot
        let participant: ChallengeParticipant
        if let index = next.participants.firstIndex(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            if let handedness { next.participants[index].handedness = handedness }
            participant = next.participants[index]
            if snapshot.currentID == participant.id, snapshot.participants[index] == participant { return participant }
        } else {
            guard let handedness else { throw BenchmarkFailure("Choose Left, Right or Switch for this player.") }
            guard trimmed.unicodeScalars.count <= 40, !trimmed.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0)
            }) else { throw BenchmarkFailure("Use a nickname of up to 40 characters on one line.") }
            participant = ChallengeParticipant(id: UUID(), name: trimmed, handedness: handedness)
            next.participants.append(participant)
        }
        next.currentID = participant.id
        try persist(next)
        return participant
    }

    func rememberSwitchSide(_ side: String) throws {
        guard side == "L" || side == "R", let current = currentParticipant, current.handedness == .switchHitter,
              current.lastSwitchSide != side, let index = participants.firstIndex(where: { $0.id == current.id }) else { return }
        var next = snapshot
        next.participants[index].lastSwitchSide = side
        try persist(next)
    }

    func attempt(for swingID: UUID) -> ChallengeAttempt? {
        snapshot.attempts.first { $0.swingID == swingID }
    }

    @discardableResult
    func record(_ attempt: ChallengeAttempt) throws -> ChallengeAttempt {
        guard attempt.valid, participants.contains(where: { $0.id == attempt.participantID }) else {
            throw BenchmarkFailure("This swing cannot be added to the leaderboard.")
        }
        if let saved = self.attempt(for: attempt.swingID) {
            guard saved == attempt else { throw BenchmarkFailure("This swing already has a different challenge result.") }
            return saved
        }
        var next = snapshot
        next.attempts.append(attempt)
        try persist(next)
        return attempt
    }

    func board(referenceID: String, versionID: String) -> [ChallengeStanding] {
        var bestByParticipant: [UUID: ChallengeAttempt] = [:]
        for attempt in snapshot.attempts where attempt.referenceID == referenceID && attempt.versionID == versionID {
            if let best = bestByParticipant[attempt.participantID], best.cosine >= attempt.cosine { continue }
            bestByParticipant[attempt.participantID] = attempt
        }
        let sorted = participants.compactMap { fan in bestByParticipant[fan.id].map { (fan, $0) } }.sorted {
            if $0.1.cosine != $1.1.cosine { return $0.1.cosine > $1.1.cosine }
            return $0.0.id.uuidString < $1.0.id.uuidString
        }
        var previous: Double?
        var rank = 0
        return sorted.enumerated().map { index, result in
            if previous != result.1.cosine { rank = index + 1 }
            previous = result.1.cosine
            return ChallengeStanding(rank: rank, participant: result.0, best: result.1)
        }
    }

    private func persist(_ next: Snapshot) throws {
        if let storageError { throw BenchmarkFailure(storageError) }
        var folder = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if deviceLocalDirectory {
            var resources = URLResourceValues()
            resources.isExcludedFromBackup = true
            try folder.setResourceValues(resources)
        }
        try JSONEncoder().encode(next).write(to: fileURL, options: .atomic)
        snapshot = next
    }
}
