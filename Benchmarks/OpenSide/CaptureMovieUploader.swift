import Foundation
import Security

struct CaptureServiceBusy: LocalizedError {
    var errorDescription: String? { "The upload service is temporarily unavailable." }
}

/// A staff-issued GCS POST policy. Only the configured release bucket is accepted.
struct CaptureUploadGrant: Decodable {
    let version: Int
    let bucket: String
    let prefix: String
    let expiresAt: String
    let fields: [String: String]

    var expiration: Date? { ISO8601DateFormatter().date(from: expiresAt) }
    var isCurrent: Bool { expiration.map { $0 > Date() } ?? false }

    static func decode(_ data: Data, for bucket: String) throws -> Self {
        guard data.count <= 32_768, let grant = try? JSONDecoder().decode(Self.self, from: data) else {
            throw BenchmarkFailure("Choose the upload access file issued by Mets staff.")
        }
        let parts = grant.prefix.components(separatedBy: "/")
        let required: Set<String> = ["Content-Type", "policy", "x-goog-algorithm", "x-goog-credential",
                                     "x-goog-date", "x-goog-signature", "success_action_status"]
        let supplied = Set(grant.fields.keys)
        guard grant.version == 1, grant.bucket == bucket, grant.expiration != nil,
              parts.count == 3, parts[0] == "captures", UUID(uuidString: parts[1]) != nil, parts[2].isEmpty,
              required.isSubset(of: supplied), supplied.isSubset(of: required.union(["bucket"])),
              grant.fields["bucket"].map({ $0 == bucket }) ?? true,
              grant.fields["x-goog-algorithm"] == "GOOG4-RSA-SHA256",
              grant.fields["Content-Type"] == "video/quicktime", grant.fields["success_action_status"] == "201",
              grant.fields.values.allSatisfy({ !$0.isEmpty && !$0.contains("\r") && !$0.contains("\n") }) else {
            throw BenchmarkFailure("This file doesn’t grant camera uploads for this MetsMocap build.")
        }
        return grant
    }
}

/// A version 2 access file pairs the phone once. The broker sends short-lived POST policies.
enum CaptureUploadAccess {
    struct Enrollment: Decodable {
        let version: Int
        let bucket: String
        let prefix: String
        let token: String
    }

    case signed(CaptureUploadGrant)
    case paired(Enrollment)

    var prefix: String {
        switch self {
        case .signed(let grant): return grant.prefix
        case .paired(let device): return device.prefix
        }
    }
    var valid: Bool {
        if case .signed(let grant) = self { return grant.isCurrent }
        return true
    }

    static func decode(_ data: Data, for bucket: String, broker: URL?) throws -> Self {
        guard data.count <= 32_768 else { throw BenchmarkFailure("The upload access file is too large.") }
        if let device = try? JSONDecoder().decode(Enrollment.self, from: data), device.version == 2 {
            let parts = device.prefix.components(separatedBy: "/")
            guard broker != nil, device.bucket == bucket, parts.count == 3, parts[0] == "captures",
                  UUID(uuidString: parts[1]) != nil, parts[2].isEmpty,
                  device.token.range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil else {
                throw BenchmarkFailure("This pairing file is for a different MetsMocap build.")
            }
            return .paired(device)
        }
        return .signed(try CaptureUploadGrant.decode(data, for: bucket))
    }

    func policy(broker: URL?) async throws -> CaptureUploadGrant {
        switch self {
        case .signed(let grant): return grant
        case .paired(let device):
            guard let broker else { throw BenchmarkFailure("Pairing is unavailable in this build.") }
            var request = URLRequest(url: broker.appendingPathComponent("v1/upload-grant"))
            request.httpMethod = "POST"
            request.setValue("Bearer " + device.token, forHTTPHeaderField: "Authorization")
            let session = CaptureMovieUploader.directSession()
            defer { session.finishTasksAndInvalidate() }
            let (data, response) = try await session.data(for: request)
            guard let status = (response as? HTTPURLResponse)?.statusCode else { throw BenchmarkFailure("Couldn’t verify upload access.") }
            if status == 401 { throw BenchmarkFailure("This iPhone’s upload access has been revoked. Ask Mets staff for a new pairing file.") }
            if status == 429 || (500...599).contains(status) { throw CaptureServiceBusy() }
            guard status == 200 else { throw BenchmarkFailure("Upload access is unavailable (HTTP \(status)). Try again later.") }
            let grant = try CaptureUploadGrant.decode(data, for: device.bucket)
            guard grant.prefix == device.prefix, grant.isCurrent else { throw BenchmarkFailure("The upload destination could not be verified.") }
            return grant
        }
    }

    private static var keychainItem: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "MetsMocap") + ".camera-uploads",
         kSecAttrAccount as String: "upload-policy"]
    }

    static func stored(for bucket: String, broker: URL?) -> Self? {
        var query = keychainItem
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return try? decode(data, for: bucket, broker: broker)
    }

    static func importFile(_ url: URL, for bucket: String, broker: URL?) throws -> Self {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: 32_769) ?? Data()
        let grant = try decode(data, for: bucket, broker: broker)
        guard grant.valid else { throw BenchmarkFailure("This upload access has expired. Ask Mets staff for a new file.") }
        var values: [String: Any] = [kSecValueData as String: data,
                                     kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let update = SecItemUpdate(keychainItem as CFDictionary, values as CFDictionary)
        if update == errSecItemNotFound {
            values.merge(keychainItem) { _, existing in existing }
            guard SecItemAdd(values as CFDictionary, nil) == errSecSuccess else {
                throw BenchmarkFailure("Couldn’t save upload access in the iPhone keychain.")
            }
        } else if update != errSecSuccess {
            throw BenchmarkFailure("Couldn’t update upload access in the iPhone keychain.")
        }
        return grant
    }
}

enum CaptureMovieUploader {
    /// Stage a streaming multipart body off the main thread. Google requires the movie to be the last part.
    private static func makeBody(movie: URL, id: UUID, grant: CaptureUploadGrant, boundary: String, to url: URL) throws {
        let size = try movie.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= 64 * 1024 * 1024 else { throw BenchmarkFailure("This clip exceeds the upload size limit or is empty.") }
        guard FileManager.default.createFile(atPath: url.path, contents: nil,
                                             attributes: [.protectionKey: FileProtectionType.complete]) else {
            throw BenchmarkFailure("Couldn’t prepare the camera clip for upload.")
        }
        let input = try FileHandle(forReadingFrom: movie)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        func write(_ text: String) throws { try output.write(contentsOf: Data(text.utf8)) }
        var fields = grant.fields
        let filename = id.uuidString.lowercased() + ".mov"
        fields["key"] = grant.prefix + filename
        for name in fields.keys.sorted() {
            try write("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(fields[name]!)\r\n")
        }
        try write("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\nContent-Type: video/quicktime\r\n\r\n")
        while let chunk = try input.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            try output.write(contentsOf: chunk)
        }
        try write("\r\n--\(boundary)--\r\n")
    }

    private final class DirectUpload: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func directSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 180
        return URLSession(configuration: configuration, delegate: DirectUpload(), delegateQueue: nil)
    }

    static func upload(movie: URL, id: UUID, grant: CaptureUploadGrant) async throws {
        guard grant.isCurrent else { throw BenchmarkFailure("Upload access has expired. Import a renewed access file.") }
        let boundary = "MetsMocap-" + UUID().uuidString
        let body = FileManager.default.temporaryDirectory.appendingPathComponent(boundary + ".multipart")
        defer { try? FileManager.default.removeItem(at: body) }
        try makeBody(movie: movie, id: id, grant: grant, boundary: boundary, to: body)
        let endpoint = URL(string: "https://storage.googleapis.com")!.appendingPathComponent(grant.bucket, isDirectory: true)
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=" + boundary, forHTTPHeaderField: "Content-Type")
        let session = directSession()
        defer { session.finishTasksAndInvalidate() }
        let (_, response) = try await session.upload(for: request, fromFile: body)
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw BenchmarkFailure("Google didn’t confirm the upload.") }
        switch status {
        case 201: return
        case 429, 500...599: throw CaptureServiceBusy()
        case 403, 409, 412: throw BenchmarkFailure("Google couldn’t confirm a new copy. Ask Mets staff to check the clip or renew upload access.")
        default: throw BenchmarkFailure("Google didn’t confirm the upload (HTTP \(status)).")
        }
    }
}

