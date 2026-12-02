import SwiftUI
import Network
import UniformTypeIdentifiers

@MainActor
final class CaptureCloudBackup: ObservableObject {
    private struct Record: Codable {
        enum Phase: String, Codable { case queued, saved, attention }
        var phase: Phase
        let automatic: Bool
        var prefix: String?
        var detail: String?
    }

    let bucket = Bundle.main.object(forInfoDictionaryKey: "MetsMocapCaptureBucket") as? String
    private let broker = (Bundle.main.object(forInfoDictionaryKey: "MetsMocapCaptureBroker") as? String).flatMap(URL.init(string:))
    @Published private(set) var access: CaptureUploadAccess?
    private var lastPolicy: CaptureUploadGrant?
    @Published private var records: [String: Record] = [:]
    @Published private(set) var sending: UUID?
    private var task: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var retryDelaySeconds = 15
    @Published private var connected = false
    private var processing = false
    private var accessRevision = 0
    private let network = NWPathMonitor()
    private let recordsKey = "cameraBackupReceipts.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: recordsKey),
           let saved = try? JSONDecoder().decode([String: Record].self, from: data) { records = saved }
        guard bucket != nil else { return }
        network.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self else { return }
                let online = path.status == .satisfied
                if online != self.connected {
                    self.connected = online
                    self.resetRetry()
                }
                self.resume()
            }
        }
        network.start(queue: DispatchQueue(label: "MetsMocap.upload-network"))
    }

    deinit { network.cancel(); retryTask?.cancel() }

    /// Staff can pair a tethered Demo in its own sandbox using the same importer as Library.
    func pairTetheredDemoIfRequested() {
        guard Bundle.main.bundleIdentifier == "com.nymets.metsmocap.performanceqa",
              ProcessInfo.processInfo.arguments.contains("-pair-demo-backup"), let bucket else { return }
        let directory = FileManager.default.temporaryDirectory
        let input = directory.appendingPathComponent("MetsMocap-Pair.json")
        let receipt = directory.appendingPathComponent("MetsMocap-Pair-result.txt")
        Task {
            var status = "Pairing failed"
            defer {
                try? FileManager.default.removeItem(at: input)
                try? Data(status.utf8).write(to: receipt, options: [.atomic, .completeFileProtection])
            }
            do {
                try configure(input)
                guard let stored = CaptureUploadAccess.stored(for: bucket, broker: broker),
                      case .paired = stored, stored.prefix == access?.prefix else { return }
                status = "Paired"
                _ = try await stored.policy(broker: broker)
                status = "Paired and upload access verified"
            } catch { return }
        }
    }

    var queuedCount: Int { records.values.filter { $0.phase == .queued }.count }
    var attentionCount: Int { records.values.filter { $0.phase == .attention }.count }

    func status(for entry: SwingLibrary.Entry) -> String? {
        guard bucket != nil, entry.source == .camera else { return nil }
        if sending == entry.id { return "Uploading" }
        guard let record = records[entry.id.uuidString] else { return nil }
        switch record.phase {
        case .saved: return "Backed up"
        case .queued:
            guard let access else { return "Waiting for pairing" }
            guard access.valid else { return "Renew upload access" }
            return connected ? "Queued for upload" : "Waiting for connection"
        case .attention: return record.detail ?? "Upload needs attention"
        }
    }

    func canBackUp(_ entry: SwingLibrary.Entry) -> Bool {
        guard bucket != nil, entry.source == .camera, entry.hasVideo, sending != entry.id else { return false }
        let phase = records[entry.id.uuidString]?.phase
        return phase == nil || phase == .attention
    }

    func configure(_ url: URL) throws {
        guard let bucket else { throw BenchmarkFailure("Cloud backup is unavailable in this build.") }
        let replacement = try CaptureUploadAccess.importFile(url, for: bucket, broker: broker)
        access = replacement
        accessRevision += 1
        lastPolicy = nil
        resetRetry()
        for (key, record) in records where record.phase == .attention && record.prefix == replacement.prefix {
            records[key]?.phase = .queued
            records[key]?.detail = nil
        }
        persist()
        resume()
    }

    func recorded(_ id: UUID) {
        guard bucket != nil, records[id.uuidString] == nil else { return }
        enqueue(id, automatic: true)
    }

    func setProcessing(_ busy: Bool) {
        processing = busy
        if !busy { resume() }
    }

    func enqueue(_ id: UUID, automatic: Bool = false) {
        let key = id.uuidString
        guard bucket != nil, records[key]?.phase != .saved, sending != id else { return }
        records[key] = Record(phase: .queued, automatic: records[key]?.automatic ?? automatic, prefix: records[key]?.prefix)
        persist()
        resume()
    }

    func retryAttention() {
        for key in records.keys where records[key]?.phase == .attention {
            records[key]?.phase = .queued
            records[key]?.detail = nil
        }
        persist()
        resume()
    }

    func resume() {
        guard let bucket, task == nil, !processing else { return }
        access = CaptureUploadAccess.stored(for: bucket, broker: broker)
        guard connected, let access, access.valid, retryTask == nil, queuedCount > 0 else { return }
        let revision = accessRevision
        task = Task {
            var attempted = Set<String>()
            while revision == accessRevision, connected, !processing, access.valid, retryTask == nil,
                  let key = records.keys.sorted().first(where: { records[$0]?.phase == .queued && !attempted.contains($0) }) {
                attempted.insert(key)
                guard let id = UUID(uuidString: key), var record = records[key] else { continue }
                if let prefix = record.prefix, prefix != access.prefix {
                    record.phase = .attention
                    record.detail = "Renew this iPhone’s original upload access before retrying."
                    records[key] = record
                    persist()
                    continue
                }
                record.prefix = access.prefix
                records[key] = record
                persist()
                sending = id
                do {
                    guard let movie = SwingLibrary.cameraMovieURL(id: id) else { throw BenchmarkFailure("The original recording is unavailable.") }
                    let grant: CaptureUploadGrant
                    if let cached = lastPolicy, cached.prefix == access.prefix,
                       (cached.expiration?.timeIntervalSinceNow ?? 0) > 60 {
                        grant = cached
                    } else {
                        grant = try await access.policy(broker: broker)
                        guard revision == accessRevision else { sending = nil; break }
                        lastPolicy = grant
                    }
                    try await CaptureMovieUploader.upload(movie: movie, id: id, grant: grant)
                    record.phase = .saved
                    record.detail = nil
                    retryDelaySeconds = 15
                } catch let error as URLError where [.notConnectedToInternet, .networkConnectionLost, .timedOut,
                        .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .dataNotAllowed].contains(error.code) {
                    if revision == accessRevision { scheduleRetry() }
                } catch is CaptureServiceBusy {
                    if revision == accessRevision { scheduleRetry() }
                } catch {
                    lastPolicy = nil
                    if revision == accessRevision && access.valid {
                        record.phase = .attention
                        record.detail = error.localizedDescription
                    }
                }
                records[key] = record
                persist()
                sending = nil
            }
            task = nil
            if revision != accessRevision { resume() }
        }
    }

    private func scheduleRetry() {
        guard connected, retryTask == nil else { return }
        let delay = retryDelaySeconds
        retryDelaySeconds = min(delay * 2, 300)
        retryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self else { return }
            self.retryTask = nil
            self.resume()
        }
    }

    private func resetRetry() {
        retryTask?.cancel()
        retryTask = nil
        retryDelaySeconds = 15
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(records) { UserDefaults.standard.set(data, forKey: recordsKey) }
    }
}

struct SwingLibraryPanel: View {
    @ObservedObject var model: BenchmarkModel
    @ObservedObject var backup: CaptureCloudBackup
    var onOpen: (SwingLibrary.Entry) -> Void
    @State private var showSettings = false

    var body: some View {
        SwingLibraryView(entries: model.libraryEntries, isLoading: model.libraryLoading, message: model.libraryMessage,
                         onOpen: onOpen, backupStatus: backup.status,
                         onBackUp: backup.bucket == nil ? nil : { entry in
                             backup.enqueue(entry.id)
                             if backup.access?.valid != true { showSettings = true }
                         }, canBackUp: backup.canBackUp,
                         onConfigureBackup: backup.bucket == nil ? nil : { showSettings = true },
                         thumbnailURL: { entry in
                             guard entry.hasVideo else { return nil }
                             if entry.source == .camera { return SwingLibrary.cameraMovieURL(for: entry) }
                             return model.samples.first { $0.id == entry.sampleID && $0.sha256 == entry.sampleSHA256 }?.url
                         })
            .task { backup.resume(); await model.refreshLibrary() }
            .sheet(isPresented: $showSettings) { CaptureBackupSettings(backup: backup) }
    }
}

private struct CaptureBackupSettings: View {
    @ObservedObject var backup: CaptureCloudBackup
    @Environment(\.dismiss) private var dismiss
    @State private var chooseFile = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Mets staff storage") {
                    Text("New camera recordings automatically back up to private Mets storage. Your swing library and tracking results stay on this iPhone.")
                        .accessibilityIdentifier("cameraBackupSummary")
                    if backup.queuedCount > 0 {
                        LabeledContent("Pending uploads", value: String(backup.queuedCount))
                            .accessibilityIdentifier("cameraBackupPending")
                    }
                    if backup.attentionCount > 0 {
                        LabeledContent("Need attention", value: String(backup.attentionCount))
                        Button("Retry failed uploads") { backup.retryAttention() }
                            .disabled(backup.access?.valid != true)
                    }
                }
                Section {
                    if case .signed(let grant) = backup.access, let expiration = grant.expiration {
                        LabeledContent("Upload access expires", value: expiration.formatted(date: .abbreviated, time: .shortened))
                    } else if case .paired = backup.access {
                        LabeledContent("This iPhone", value: "Paired")
                    }
                    Button(backup.access == nil ? "Import upload access file" : "Replace upload access") { chooseFile = true }
                        .accessibilityIdentifier("importCaptureGrant")
                } header: {
                    Text("Upload access")
                } footer: {
                    Text(backup.access?.valid == true
                         ? "Pending recordings upload when MetsMocap is open and this iPhone is online."
                         : "Import the access file from Mets staff to upload pending recordings. Until then, recordings stay on this iPhone.")
                }
                if let error { Text(error).foregroundStyle(.orange).accessibilityLabel(error) }
            }
            .navigationTitle("Cloud backup")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .fileImporter(isPresented: $chooseFile, allowedContentTypes: [.json]) { result in
                do { try backup.configure(result.get()); error = nil }
                catch { self.error = error.localizedDescription }
            }
        }
    }
}

