import Combine
import CryptoKit
import Foundation
import Security

struct CompetitionRow: Decodable, Identifiable {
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
    case message(String)
    case http(Int)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        case .http(401), .http(403): return "Room access was declined. Enter the competition code again."
        case .http(400), .http(422): return "This score could not be accepted by the competition."
        case .http(409): return "This competition board is full."
        case .http: return "The competition is unavailable right now."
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
    @Published private(set) var isJoined = false
    @Published private(set) var status: String?
    @Published private var snapshots: [String: [CompetitionRow]] = [:]
    private var requests: [String: Int] = [:]
    private var outbox: CompetitionOutbox?
    private var credential: String?
    private var membership = UUID()
    private var pairingRequest = UUID()
    private var draining: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var retrySeconds = 5
    private let origin: URL?
    private let session: URLSession
    var isConfigured: Bool { origin != nil }

    init() {
        let value = Bundle.main.object(forInfoDictionaryKey: "MetsMocapCompetitionOrigin") as? String
        origin = Self.originURL(value)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 12
        session = URLSession(configuration: configuration, delegate: CompetitionDirectConnection(), delegateQueue: nil)
        if let origin {
            let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("FavoriteMetCompetition", isDirectory: true)
                .appendingPathComponent(Self.digest(origin.absoluteString) + ".json")
            do { outbox = try CompetitionOutbox(file: file) }
            catch { status = "The pending competition scores could not be opened." }
            credential = readCode()
            isJoined = credential != nil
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

    static func boardID(referenceID: String, versionID: String) -> String {
        digest("\(versionID.utf8.count):\(versionID)\(referenceID.utf8.count):\(referenceID)")
    }

    func rows(for referenceID: String, versionID: String) -> [CompetitionRow] {
        snapshots[Self.boardID(referenceID: referenceID, versionID: versionID)] ?? []
    }

    func hasSnapshot(referenceID: String, versionID: String) -> Bool {
        snapshots[Self.boardID(referenceID: referenceID, versionID: versionID)] != nil
    }

    func join(code: String) async throws {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard origin != nil, (1...256).contains(trimmed.utf8.count),
              trimmed.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw CompetitionFailure.message("Enter a valid competition code.")
        }
        let requestID = UUID()
        pairingRequest = requestID
        _ = try await boardRequest(board: Self.boardID(referenceID: "", versionID: ""), item: nil, token: trimmed)
        guard requestID == pairingRequest else { throw CancellationError() }
        try saveCode(trimmed)
        credential = trimmed
        isJoined = true
        status = nil
        startDrain()
    }

    func leave() {
        pairingRequest = UUID()
        do {
            try outbox?.clear()
            try saveCode(nil)
            stopMembership()
            status = nil
        } catch { status = "Couldn’t leave the competition on this device." }
    }

    func resume() {
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-pair-demo-competition") {
            importSimulatorCode()
        }
        #endif
        if credential == nil { credential = readCode(); isJoined = credential != nil }
        startDrain()
    }

    func enqueue(attempt: ChallengeAttempt, nickname: String) {
        guard isJoined else { return }
        let trimmed = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...40).contains(trimmed.unicodeScalars.count),
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            status = "Choose a nickname of 1–40 characters for competition scores."
            return
        }
        guard (-1...1).contains(attempt.cosine), outbox != nil else {
            status = "This score could not be queued. Your local score is saved."
            return
        }
        let item = CompetitionSubmission(boardID: Self.boardID(referenceID: attempt.referenceID,
            versionID: attempt.versionID), participantID: attempt.participantID, nickname: trimmed, score: attempt.cosine)
        do { try outbox?.enqueue(item); startDrain() }
        catch { status = "This score could not be queued. Your local score is saved." }
    }

    func refresh(referenceID: String, versionID: String) async {
        guard let credential else { return }
        startDrain()
        let board = Self.boardID(referenceID: referenceID, versionID: versionID)
        let epoch = membership, sequence = nextRequest(for: board)
        do {
            let rows = try await boardRequest(board: board, item: nil, token: credential)
            guard epoch == membership, !Task.isCancelled else { return }
            apply(rows, for: board, sequence: sequence)
            if outbox?.pending.isEmpty == true { status = nil }
        } catch {
            guard epoch == membership, !Task.isCancelled else { return }
            handleFailure(error, submitting: false)
        }
    }

    private func startDrain() {
        guard draining == nil, let credential, outbox?.pending.isEmpty == false else { return }
        retry?.cancel(); retry = nil
        let epoch = membership
        draining = Task {
            defer { if membership == epoch { draining = nil } }
            while membership == epoch, !Task.isCancelled, let item = outbox?.pending.first {
                do {
                    let rows = try await boardRequest(board: item.boardID, item: item, token: credential)
                    guard membership == epoch, !Task.isCancelled else { return }
                    try outbox?.acknowledge(item)
                    // Ignore a GET already in flight that might have read the board before this write.
                    _ = nextRequest(for: item.boardID)
                    snapshots[item.boardID] = rows
                    retrySeconds = 5
                    status = nil
                } catch {
                    guard membership == epoch, !Task.isCancelled else { return }
                    handleFailure(error, submitting: true)
                    if case CompetitionFailure.http(let code) = error, [400, 409, 422].contains(code) {
                        do { try outbox?.acknowledge(item) } catch { return }
                        continue
                    }
                    if isJoined { scheduleRetry() }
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

    private func apply(_ rows: [CompetitionRow], for board: String, sequence: Int) {
        if requests[board] == sequence || snapshots[board] == nil { snapshots[board] = rows }
    }

    private func stopMembership() {
        membership = UUID()
        draining?.cancel(); draining = nil
        retry?.cancel(); retry = nil
        credential = nil
        isJoined = false
        snapshots = [:]
        requests = [:]
    }

    private func handleFailure(_ error: Error, submitting: Bool) {
        if case CompetitionFailure.http(let code) = error {
            if code == 401 || code == 403 { try? saveCode(nil); stopMembership() }
            if [400, 401, 403, 409, 422].contains(code) { status = error.localizedDescription; return }
        }
        status = submitting || outbox?.pending.isEmpty == false
            ? "Score queued. It will sync when the competition is reachable."
            : "Couldn’t refresh the competition. Check your connection."
    }

    private func boardRequest(board: String, item: CompetitionSubmission?, token: String) async throws -> [CompetitionRow] {
        guard let origin else { throw CompetitionFailure.message("Competition is unavailable in this build.") }
        var url = origin.appendingPathComponent("v1/boards").appendingPathComponent(board)
        if let item { url = url.appendingPathComponent("players").appendingPathComponent(item.participantID.uuidString.lowercased()) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if let item {
            struct Score: Encodable { let nickname: String; let score: Double }
            request.httpMethod = "PUT"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(Score(nickname: item.nickname, score: item.score))
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw CompetitionFailure.http((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        struct Board: Decodable { let rows: [CompetitionRow] }
        let rows = try JSONDecoder().decode(Board.self, from: data).rows
        guard rows.allSatisfy({ (-1...1).contains($0.score) && $0.rank >= 1 }),
              Set(rows.map(\.participantID)).count == rows.count else {
            throw CompetitionFailure.message("The shared leaderboard could not be read.")
        }
        return rows
    }

    private var keychainQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "MetsMocap") + ".competition",
         kSecAttrAccount as String: origin?.absoluteString ?? ""]
    }

    private func readCode() -> String? {
        guard origin != nil else { return nil }
        var query = keychainQuery
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func saveCode(_ code: String?) throws {
        let result: OSStatus
        if let code {
            var values: [String: Any] = [kSecValueData as String: Data(code.utf8),
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
            let update = SecItemUpdate(keychainQuery as CFDictionary, values as CFDictionary)
            if update == errSecItemNotFound {
                values.merge(keychainQuery) { value, _ in value }
                result = SecItemAdd(values as CFDictionary, nil)
            } else { result = update }
        } else {
            let deletion = SecItemDelete(keychainQuery as CFDictionary)
            result = deletion == errSecItemNotFound ? errSecSuccess : deletion
        }
        guard result == errSecSuccess else { throw CompetitionFailure.message("Couldn’t save competition access in the device keychain.") }
    }

    #if targetEnvironment(simulator)
    private func importSimulatorCode() {
        let folder = FileManager.default.temporaryDirectory
        let file = folder.appendingPathComponent("MetsMocap-Competition.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        struct Pairing: Decodable { let origin: String; let code: String }
        let result = folder.appendingPathComponent("MetsMocap-Competition-result.txt")
        do {
            defer { try? FileManager.default.removeItem(at: file) }
            let input = try FileHandle(forReadingFrom: file)
            defer { try? input.close() }
            let data = try input.read(upToCount: 2049) ?? Data()
            guard data.count <= 2048 else { throw CompetitionFailure.message("Invalid pairing file.") }
            let pair = try JSONDecoder().decode(Pairing.self, from: data)
            guard let origin, Self.originURL(pair.origin) == origin else {
                throw CompetitionFailure.message("This code belongs to another competition.")
            }
            try "Verifying".write(to: result, atomically: true, encoding: .utf8)
            Task {
                do {
                    try await join(code: pair.code)
                    try "Joined".write(to: result, atomically: true, encoding: .utf8)
                } catch { try? "Pairing failed".write(to: result, atomically: true, encoding: .utf8) }
            }
        } catch { try? "Pairing failed".write(to: result, atomically: true, encoding: .utf8) }
    }
    #endif
}
