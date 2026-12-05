import CryptoKit
import DeviceCheck
import Foundation
import Security
import UIKit

struct CaptureServiceBusy: LocalizedError {
    var errorDescription: String? { "Sync will retry when the service is available." }
}

enum CaptureBroker {
    static var origin: URL? {
        guard let text = Bundle.main.object(forInfoDictionaryKey: "MetsMocapCaptureBroker") as? String,
              let url = URL(string: text), url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { return nil }
        if url.scheme == "https" { return url }
        #if targetEnvironment(simulator)
        if url.scheme == "http", url.host == "127.0.0.1" { return url }
        #endif
        return nil
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }
    static let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)

    static func post(origin: URL, path: String, body: [String: Any], bearer: String? = nil) async throws -> [String: Any] {
        var request = URLRequest(url: origin.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let bearer { request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        guard let code = (response as? HTTPURLResponse)?.statusCode else { throw CaptureServiceBusy() }
        if code == 409 { throw BenchmarkFailure("A different file already exists for this capture reference.") }
        guard code == 200, let result = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw CaptureServiceBusy() }
        return result
    }
}

/// Install-scoped identity shared by capture sync and the global scoreboard.
actor CaptureDeviceIdentity {
    static let shared = CaptureDeviceIdentity()
    private var preparing: Task<String, Error>?

    func bearer() async throws -> String {
        guard let origin = CaptureBroker.origin else { throw CaptureServiceBusy() }
        if let saved = try read(origin) { return saved }
        if let preparing { return try await preparing.value }
        let action = Task<String, Error> { try await self.enroll(origin) }
        preparing = action
        defer { preparing = nil }
        return try await action.value
    }

    private func item(_ origin: URL) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "MetsMocap") + ".device-v2",
         kSecAttrAccount as String: origin.absoluteString]
    }

    private func read(_ origin: URL) throws -> String? {
        var query = item(origin)
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data, let token = String(data: data, encoding: .utf8)
        else { throw CaptureServiceBusy() }
        return token
    }

    private func store(_ token: String, origin: URL) throws {
        var query = item(origin)
        query[kSecValueData as String] = Data(token.utf8)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else { throw CaptureServiceBusy() }
    }

    private func enroll(_ origin: URL) async throws -> String {
        #if targetEnvironment(simulator)
        let seed = FileManager.default.temporaryDirectory.appendingPathComponent("MetsMocap-Simulator.json")
        guard let raw = try? Data(contentsOf: seed), let record = try? JSONDecoder().decode([String: String].self, from: raw),
              record["origin"] == origin.absoluteString, let token = record["token"], token.count == 43
        else { throw CaptureServiceBusy() }
        _ = try await CaptureBroker.post(origin: origin, path: "v2/device/check", body: [:], bearer: token)
        try store(token, origin: origin)
        try? FileManager.default.removeItem(at: seed)
        return token
        #else
        let service = DCAppAttestService.shared
        guard service.isSupported else { throw CaptureServiceBusy() }
        // Preserve a completed attestation over delivery interruptions, so retries don't consume Apple key quota.
        let staging = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AppAttestPending.json")
        if let data = try? Data(contentsOf: staging), let saved = try? JSONDecoder().decode([String:String].self, from: data),
           saved["origin"] == origin.absoluteString, let token = saved["token"] {
            if (try? await CaptureBroker.post(origin: origin, path: "v2/device/check", body: [:], bearer: token)) != nil {
                try store(token, origin: origin); try? FileManager.default.removeItem(at: staging); return token
            }
            if let challenge = saved["challenge"], let expiry = Double(challenge.components(separatedBy: ".")[0]),
               expiry > Date().timeIntervalSince1970, let key = saved["keyID"], let proof = saved["attestation"] {
                try await exchange(origin: origin, token: token, challenge: challenge, key: key, proof: proof)
                try store(token, origin: origin); try? FileManager.default.removeItem(at: staging); return token
            }
        }
        let challengeInfo = try await CaptureBroker.post(origin: origin, path: "v2/device/challenge", body: [:])
        guard let challenge = challengeInfo["challenge"] as? String else { throw CaptureServiceBusy() }
        var buffer = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, buffer.count, &buffer) == errSecSuccess else { throw CaptureServiceBusy() }
        let token = Data(buffer).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let key = try await service.generateKey()
        let clientHash = Data(SHA256.hash(data: Data((challenge + "\n" + digest(token)).utf8)))
        let proof = try await service.attestKey(key, clientDataHash: clientHash).base64EncodedString()
        let pending = ["origin": origin.absoluteString, "token": token, "keyID": key, "challenge": challenge, "attestation": proof]
        try JSONEncoder().encode(pending).write(to: staging, options: [.atomic, .completeFileProtection])
        var protected = staging; var values = URLResourceValues(); values.isExcludedFromBackup = true
        try protected.setResourceValues(values)
        try await exchange(origin: origin, token: token, challenge: challenge, key: key, proof: proof)
        try store(token, origin: origin)
        try? FileManager.default.removeItem(at: staging)
        return token
        #endif
    }

    private func digest(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private func exchange(origin: URL, token: String, challenge: String, key: String, proof: String) async throws {
        _ = try await CaptureBroker.post(origin: origin, path: "v2/device/enroll",
            body: ["challenge": challenge, "keyID": key, "attestation": proof, "tokenHash": digest(token)])
    }
}

/// Reattach when iOS wakes the physical app to report a background GCS upload.
final class CaptureBackgroundDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == CaptureBackgroundTransfer.identifier else { completionHandler(); return }
        CaptureBackgroundTransfer.shared.receiveBackgroundEvents(completionHandler)
    }
}

private final class CaptureBackgroundTransfer: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = CaptureBackgroundTransfer()
    static let identifier = (Bundle.main.bundleIdentifier ?? "MetsMocap") + ".capture-sync-v2"
    // Serialize delegate delivery, session construction and waiter installation.
    private let state = DispatchQueue(label: "MetsMocap.background-transfers")
    private var waiters: [Int: CheckedContinuation<Void, Error>] = [:]
    private var eventsComplete: (() -> Void)?
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.waitsForConnectivity = true
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()
    func receiveBackgroundEvents(_ done: @escaping () -> Void) {
        state.async { self.eventsComplete = done; _ = self.session }
    }
    func upload(request: URLRequest, file: URL, identity: String) async throws {
        try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, Error>) in
            state.async {
                self.session.getAllTasks { tasks in
                    self.state.async {
                        // Restored requests continue in the iOS daemon. Next broker call can verify the saved object.
                        if tasks.contains(where: { $0.taskDescription == identity && $0.state == .running }) {
                            waiter.resume(throwing: CaptureServiceBusy()); return
                        }
                        let task = self.session.uploadTask(with: request, fromFile: file)
                        task.taskDescription = identity
                        self.waiters[task.taskIdentifier] = waiter
                        task.resume()
                    }
                }
            }
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let ok = (task.response as? HTTPURLResponse).map { [200, 201].contains($0.statusCode) } == true
        state.async {
            guard let waiter = self.waiters.removeValue(forKey: task.taskIdentifier) else { return }
            if let error { waiter.resume(throwing: error) }
            else if ok { waiter.resume() }
            else { waiter.resume(throwing: CaptureServiceBusy()) }
        }
    }
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        state.async {
            let done = self.eventsComplete; self.eventsComplete = nil
            DispatchQueue.main.async { done?() }
        }
    }
}

enum CaptureMovieUploader {
    static func upload(file: URL, name: String, id: UUID, origin: URL) async throws {
        let bearer = try await CaptureDeviceIdentity.shared.bearer()
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var digest = Insecure.MD5(), count = 0
        while let chunk = try input.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try Task.checkCancellation(); digest.update(data: chunk); count += chunk.count
        }
        let response = try await CaptureBroker.post(origin: origin, path: "v2/captures/upload",
            body: ["captureID": id.uuidString.lowercased(), "artifact": name,
                   "byteCount": count, "md5": Data(digest.finalize()).base64EncodedString()], bearer: bearer)
        if response["saved"] as? Bool == true { return }
        guard let text = response["session"] as? String, let url = URL(string: text),
              url.scheme == "https", url.host == "storage.googleapis.com", url.user == nil, url.password == nil
        else { throw CaptureServiceBusy() }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue(name == "original.mov" ? "video/quicktime" : "application/json", forHTTPHeaderField: "Content-Type")
        #if targetEnvironment(simulator)
        let (_, reply) = try await CaptureBroker.session.upload(for: request, fromFile: file)
        guard let status = (reply as? HTTPURLResponse)?.statusCode, [200,201].contains(status) else {
            // Including 412: next preflight verifies the existing object's hash and size.
            throw CaptureServiceBusy()
        }
        #else
        try await CaptureBackgroundTransfer.shared.upload(request: request, file: file,
                                                          identity: id.uuidString + "/" + name)
        #endif
    }
}
