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
    @Published private(set) var automatic = UserDefaults.standard.bool(forKey: "automaticallyBackUpCaptures")
    @Published private var records: [String: Record] = [:]
    @Published private(set) var sending: UUID?
    private var task: Task<Void, Never>?
    private var connected = false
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
                self?.connected = path.status == .satisfied
                self?.resume()
            }
        }
        network.start(queue: DispatchQueue(label: "MetsMocap.upload-network"))
    }

    deinit { network.cancel() }

    func status(for entry: SwingLibrary.Entry) -> String? {
        guard entry.source == .camera else { return nil }
        if sending == entry.id { return "Uploading" }
        guard let record = records[entry.id.uuidString] else { return nil }
        switch record.phase {
        case .saved: return "Backed up"
        case .queued: return access?.valid == true ? "Queued for upload" : "Upload access needed"
        case .attention: return record.detail ?? "Upload needs attention"
        }
    }

    func canBackUp(_ entry: SwingLibrary.Entry) -> Bool {
        entry.source == .camera && sending != entry.id && records[entry.id.uuidString]?.phase != .saved
    }

    func configure(_ url: URL) throws {
        guard let bucket else { throw BenchmarkFailure("Cloud backup is unavailable in this build.") }
        access = try CaptureUploadAccess.importFile(url, for: bucket, broker: broker)
        accessRevision += 1
        lastPolicy = nil
        resume()
    }

    func setAutomatic(_ enabled: Bool) {
        automatic = enabled
        UserDefaults.standard.set(enabled, forKey: "automaticallyBackUpCaptures")
        if !enabled {
            records = records.filter { $0.value.phase == .saved || !$0.value.automatic || $0.key == sending?.uuidString }
            persist()
        }
    }

    func recorded(_ id: UUID) {
        if automatic, bucket != nil, records[id.uuidString] == nil { enqueue(id, automatic: true) }
    }

    func setProcessing(_ busy: Bool) {
        processing = busy
        if !busy { resume() }
    }

    func enqueue(_ id: UUID, automatic: Bool = false) {
        let key = id.uuidString
        guard records[key]?.phase != .saved, sending != id else { return }
        records[key] = Record(phase: .queued, automatic: automatic, prefix: records[key]?.prefix)
        persist()
        resume()
    }

    func resume() {
        guard let bucket, task == nil, !processing else { return }
        access = CaptureUploadAccess.stored(for: bucket, broker: broker)
        guard connected, let access, access.valid else { return }
        let revision = accessRevision
        task = Task {
            // Attempt each queued recording once per connectivity change, foreground activation or manual retry.
            // A failed request keeps its local movie and its original destination.
            var attempted = Set<String>()
            while revision == accessRevision, connected, !processing,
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
                        lastPolicy = grant
                    }
                    try await CaptureMovieUploader.upload(movie: movie, id: id, grant: grant)
                    record.phase = .saved
                    record.detail = nil
                } catch let error as URLError where [.notConnectedToInternet, .networkConnectionLost, .timedOut].contains(error.code) {
                    record.phase = .queued
                } catch is CaptureServiceBusy {
                    record.phase = .queued
                } catch {
                    lastPolicy = nil
                    record.phase = .attention
                    record.detail = error.localizedDescription
                }
                if !automatic && record.automatic && record.phase != .saved { records[key] = nil }
                else { records[key] = record }
                persist()
                sending = nil
            }
            task = nil
            if revision != accessRevision { resume() }
        }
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
    @State private var selected: SwingLibrary.Entry?

    var body: some View {
        SwingLibraryView(entries: model.libraryEntries, isLoading: model.libraryLoading, message: model.libraryMessage,
                         onOpen: onOpen, backupStatus: backup.status,
                         onBackUp: backup.bucket == nil ? nil : { entry in
                             if backup.access?.valid == true { selected = entry }
                             else { showSettings = true }
                         }, canBackUp: backup.canBackUp,
                         onConfigureBackup: backup.bucket == nil ? nil : { showSettings = true },
                         thumbnailURL: { entry in
                             guard entry.hasVideo else { return nil }
                             if entry.source == .camera { return SwingLibrary.cameraMovieURL(for: entry) }
                             return model.samples.first { $0.id == entry.sampleID && $0.sha256 == entry.sampleSHA256 }?.url
                         })
            .task { backup.resume(); await model.refreshLibrary() }
            .sheet(isPresented: $showSettings) { CaptureBackupSettings(backup: backup) }
            .alert("Back up this camera clip?", isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } }),
                   presenting: selected) { entry in
                Button("Back Up") { backup.enqueue(entry.id) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("The original video will be saved to private Mets storage for authorized staff. Your tracking and match results stay on this iPhone.")
            }
    }
}

private struct CaptureBackupSettings: View {
    @ObservedObject var backup: CaptureCloudBackup
    @Environment(\.dismiss) private var dismiss
    @State private var chooseFile = false
    @State private var confirmAutomatic = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Mets staff storage") {
                    Text("Back up original camera videos to private Google Cloud storage for authorized Mets staff. Your swing library and tracking results stay on this iPhone.")
                    if case .signed(let grant) = backup.access, let expiration = grant.expiration {
                        LabeledContent("Upload access expires", value: expiration.formatted(date: .abbreviated, time: .shortened))
                    } else if case .paired = backup.access {
                        LabeledContent("This iPhone", value: "Paired")
                    }
                    Button(backup.access == nil ? "Import upload access file" : "Replace upload access") { chooseFile = true }
                        .accessibilityIdentifier("importCaptureGrant")
                    if backup.access?.valid != true { Text("Mets staff can provide an access file for this iPhone.").font(.footnote) }
                }
                Section {
                    Toggle("Automatically back up new recordings", isOn: Binding(get: { backup.automatic }, set: { enabled in
                        if enabled { confirmAutomatic = true } else { backup.setAutomatic(false) }
                    }))
                    .disabled(!backup.automatic && backup.access?.valid != true)
                    .accessibilityIdentifier("automaticCaptureBackup")
                } footer: {
                    Text("With automatic backup off, you can back up individual camera clips from Library. Queued uploads resume when you open the app with an internet connection and valid access.")
                }
                if let error { Text(error).foregroundStyle(.orange).accessibilityLabel(error) }
            }
            .navigationTitle("Cloud backup")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .fileImporter(isPresented: $chooseFile, allowedContentTypes: [.json]) { result in
                do { try backup.configure(result.get()); error = nil }
                catch { self.error = error.localizedDescription }
            }
            .alert("Back up future camera recordings?", isPresented: $confirmAutomatic) {
                Button("Enable Backup") { backup.setAutomatic(true) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("New camera recordings will be uploaded for Mets staff, including recordings that cannot be tracked. You can switch this off at any time.")
            }
        }
    }
}

