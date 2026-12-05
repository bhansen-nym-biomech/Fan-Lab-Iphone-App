import Combine
import CryptoKit
import Foundation

struct CompetitionRow: Codable, Identifiable {
    let participantID: UUID
    let nickname: String
    let score: Double
    let rank: Int
    var id: UUID { participantID }
    var percent: Int { Int((score * 100).rounded()) }
}

struct CompetitionSubmission: Codable, Equatable {
    let boardID: String
    let participantID: UUID
    let nickname: String
    let score: Double
}

/// Each device needs to deliver only its strongest pending score on each board.
/// A response for an older score must leave a newer pending score in place.
struct CompetitionOutbox {
    let file: URL
    private(set) var pending: [CompetitionSubmission]

    init(file: URL) throws {
        self.file = file
        do { pending = try JSONDecoder().decode([CompetitionSubmission].self, from: Data(contentsOf: file)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { pending = [] }
    }

    mutating func enqueue(_ item: CompetitionSubmission) throws {
        var next = pending
        if let index = next.firstIndex(where: { $0.boardID == item.boardID && $0.participantID == item.participantID }) {
            guard next[index].score < item.score else { return }
            next[index] = item
        } else { next.append(item) }
        try save(next)
    }

    mutating func acknowledge(_ item: CompetitionSubmission) throws {
        if pending.contains(item) { try save(pending.filter { $0 != item }) }
    }

    mutating func clear() throws {
        if !pending.isEmpty { try save([]) }
    }

    private mutating func save(_ next: [CompetitionSubmission]) throws {
        var folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try folder.setResourceValues(attributes)
        try JSONEncoder().encode(next).write(to: file, options: .atomic)
        pending = next
    }
}

private enum CompetitionFailure: LocalizedError {
    case unavailable
    case http(Int)
    case invalidStandings

    var errorDescription: String? {
        switch self {
        case .unavailable: return "The leaderboard is unavailable in this build."
        case .invalidStandings: return "The standings could not be read."
        case .http(400), .http(404), .http(422): return "This score is ineligible for this leaderboard."
        case .http(403): return "This player’s score belongs to a different device."
        case .http(409): return "This leaderboard is full."
        case .http: return "Couldn’t reach the leaderboard."
        }
    }
}

private final class CompetitionDirectConnection: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

@MainActor
final class FavoriteMetCompetition: ObservableObject {
    @Published private(set) var status: String?
    @Published private var snapshots: [String: [CompetitionRow]] = [:]
    private var requests: [String: Int] = [:]
    private var outbox: CompetitionOutbox?
    private var draining: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var retrySeconds = 5
    private let origin: URL?
    private let session: URLSession
    private let bearer: () async throws -> String
    var isConfigured: Bool { origin != nil }

    init(bearer: @escaping () async throws -> String) {
        self.bearer = bearer
        let value = Bundle.main.object(forInfoDictionaryKey: "MetsMocapCompetitionOrigin") as? String
        origin = Self.originURL(value)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 12
        session = URLSession(configuration: configuration, delegate: CompetitionDirectConnection(), delegateQueue: nil)
        if let origin {
            // Old invitation-room submissions keep their own outbox and never appear on global boards.
            let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("FavoriteMetGlobal", isDirectory: true)
                .appendingPathComponent(Self.digest(origin.absoluteString) + ".json")
            do { outbox = try CompetitionOutbox(file: file) }
            catch { status = "The pending scores could not be opened." }
        }
    }

    private static func originURL(_ text: String?) -> URL? {
        guard let text, let parts = URLComponents(string: text), let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/" else { return nil }
        #if targetEnvironment(simulator)
        let local = parts.scheme == "http" && ["127.0.0.1", "::1", "[::1]"].contains(host)
        #else
        let local = false
        #endif
        guard parts.scheme == "https" || local else { return nil }
        var normalized = parts
        normalized.path = ""
        return normalized.url
    }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The roster's canonical player ID groups both references for a switch hitter.
    static func boardID(referenceID: String, versionID: String) -> String {
        digest("global-v2/\(versionID.utf8.count):\(versionID)\(referenceID.utf8.count):\(referenceID)")
    }

    func rows(for referenceID: String, versionID: String) -> [CompetitionRow] {
        snapshots[Self.boardID(referenceID: referenceID, versionID: versionID)] ?? []
    }

    func hasSnapshot(referenceID: String, versionID: String) -> Bool {
        snapshots[Self.boardID(referenceID: referenceID, versionID: versionID)] != nil
    }

    func resume() { startDrain() }

    func enqueue(attempt: ChallengeAttempt, nickname: String) {
        guard let player = attempt.globalBoardPlayerID, !player.isEmpty,
              !attempt.versionID.hasSuffix("|film-room") else { return }
        let trimmed = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...40).contains(trimmed.unicodeScalars.count),
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              (-1...1).contains(attempt.cosine), outbox != nil else {
            status = "Your swing is saved, but its score could not be queued."
            return
        }
        let board = Self.boardID(referenceID: player, versionID: attempt.versionID)
        do {
            try outbox?.enqueue(CompetitionSubmission(boardID: board, participantID: attempt.participantID,
                                                      nickname: trimmed, score: attempt.cosine))
            startDrain()
        } catch { status = "Your swing is saved, but its score could not be queued." }
    }

    func refresh(referenceID: String, versionID: String) async {
        let board = Self.boardID(referenceID: referenceID, versionID: versionID)
        let sequence = nextRequest(for: board)
        do {
            let rows = try await boardRequest(board: board, item: nil)
            guard !Task.isCancelled, requests[board] == sequence else { return }
            snapshots[board] = rows
            if outbox?.pending.isEmpty == true { status = nil }
        } catch {
            guard !Task.isCancelled, requests[board] == sequence else { return }
            status = (outbox?.pending.isEmpty == false) ? "Score saved. Waiting to sync." : "Couldn’t refresh the standings."
        }
    }

    private func startDrain() {
        guard draining == nil, outbox?.pending.isEmpty == false else { return }
        retry?.cancel(); retry = nil
        draining = Task {
            defer { draining = nil }
            while !Task.isCancelled, let item = outbox?.pending.first {
                do {
                    let rows = try await boardRequest(board: item.boardID, item: item)
                    try outbox?.acknowledge(item)
                    _ = nextRequest(for: item.boardID)
                    snapshots[item.boardID] = rows
                    retrySeconds = 5
                    status = nil
                } catch {
                    if case CompetitionFailure.http(let code) = error, [400, 403, 404, 409, 422].contains(code) {
                        status = error.localizedDescription
                        do { try outbox?.acknowledge(item) } catch { return }
                        continue
                    }
                    status = "Score saved. Waiting to sync."
                    scheduleRetry()
                    return
                }
            }
        }
    }

    private func scheduleRetry() {
        retry?.cancel()
        let seconds = retrySeconds
        retrySeconds = min(60, retrySeconds * 2)
        retry = Task {
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            retry = nil
            startDrain()
        }
    }

    private func nextRequest(for board: String) -> Int {
        requests[board, default: 0] += 1
        return requests[board] ?? 0
    }

    private func boardRequest(board: String, item: CompetitionSubmission?) async throws -> [CompetitionRow] {
        guard let origin else { throw CompetitionFailure.unavailable }
        var url = origin.appendingPathComponent("v2/boards").appendingPathComponent(board)
        if let item { url = url.appendingPathComponent("players").appendingPathComponent(item.participantID.uuidString.lowercased()) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        let token = try await bearer()
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if let item {
            struct Score: Encodable { let nickname: String; let score: Double }
            request.httpMethod = "PUT"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(Score(nickname: item.nickname, score: item.score))
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw CompetitionFailure.unavailable }
        guard http.statusCode == 200 else {
            // An intermediary can also return 403/404. Only a rejection from the board API is final.
            struct Rejection: Decodable { let error: String }
            let reason = try? JSONDecoder().decode(Rejection.self, from: data).error
            if let reason, ["invalid_score", "invalid_board", "unknown_target", "other_device", "board_full"].contains(reason) {
                throw CompetitionFailure.http(http.statusCode)
            }
            throw CompetitionFailure.unavailable
        }
        struct Board: Decodable { let rows: [CompetitionRow] }
        let rows = try JSONDecoder().decode(Board.self, from: data).rows
        guard rows.allSatisfy({ (-1...1).contains($0.score) && $0.rank >= 1 }),
              Set(rows.map(\.participantID)).count == rows.count else {
            throw CompetitionFailure.invalidStandings
        }
        return rows
    }
}
