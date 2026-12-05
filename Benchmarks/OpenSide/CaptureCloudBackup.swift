import SwiftUI
import Network

@MainActor
final class CaptureCloudBackup: ObservableObject {
    private struct Receipt: Codable {
        var saved: Set<String> = []
        var issue: String?
    }
    let bucket = Bundle.main.object(forInfoDictionaryKey: "MetsMocapCaptureBucket") as? String
    @Published private var receipts: [String: Receipt] = [:]
    @Published private(set) var sending: UUID?
    @Published private var connected = false
    private var loop: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var backoff = 5
    private let network = NWPathMonitor()
    private let key = "cameraSyncReceipts.v2"

    init() {
        if let saved = UserDefaults.standard.data(forKey: key),
           let records = try? JSONDecoder().decode([String: Receipt].self, from: saved) { receipts = records }
        guard bucket != nil, CaptureBroker.origin != nil else { return }
        // Reconcile all surviving originals, including older movie-only backups and interrupted saves.
        let originals = SwingLibrary.directory.appendingPathComponent("Originals")
        let existing = (try? FileManager.default.contentsOfDirectory(at: originals, includingPropertiesForKeys: nil)) ?? []
        for url in existing where url.pathExtension == "mov" {
            guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent), receipts[id.uuidString] == nil else { continue }
            receipts[id.uuidString] = Receipt()
        }
        Task(priority: .utility) {
            let ids = await Task.detached(priority: .utility) { SwingLibrary.recoverCameraAnalytics() }.value
            for id in ids where self.receipts[id.uuidString] == nil { self.receipts[id.uuidString] = Receipt() }
            self.persist(); self.resume()
        }
        persist()
        network.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self else { return }
                self.connected = path.status == .satisfied
                if self.connected { self.resetRetry(); self.resume() }
            }
        }
        network.start(queue: DispatchQueue(label: "MetsMocap.sync-network"))
    }
    deinit { network.cancel(); retry?.cancel(); loop?.cancel() }

    private func pending(_ id: UUID) -> [(String, URL)] {
        let sent = receipts[id.uuidString]?.saved ?? []
        return SwingLibrary.syncArtifacts(for: id).filter { !sent.contains($0.0) }
    }
    var pendingCount: Int { receipts.keys.compactMap(UUID.init(uuidString:)).filter { !pending($0).isEmpty }.count }
    func status(for entry: SwingLibrary.Entry) -> String? {
        guard bucket != nil, entry.source == .camera, let receipt = receipts[entry.id.uuidString] else { return nil }
        if sending == entry.id { return "Syncing" }
        if receipt.issue != nil { return "Sync needs attention" }
        return pending(entry.id).isEmpty ? "Synced" : connected ? "Queued" : "Waiting for network"
    }
    func captured(_ id: UUID, side: String, at date: Date) {
        do {
            try SwingLibrary.saveCaptureStatus(id: id, name: "capture.json",
                fields: ["battingSide": side, "capturedAt": ISO8601DateFormatter().string(from: date),
                         "appBuild": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""])
        } catch { metadataError(id) }
        recorded(id)
    }
    func failed(_ id: UUID, stage: String, reason: String) {
        guard SwingLibrary.cameraMovieURL(id: id) != nil else { return }
        do {
            try SwingLibrary.saveCaptureStatus(id: id, name: "failure.json", fields: ["stage": stage,
                "reason": String(reason.prefix(512)), "failedAt": ISO8601DateFormatter().string(from: Date())])
        } catch { metadataError(id) }
        recorded(id)
    }
    private func metadataError(_ id: UUID) {
        var record = receipts[id.uuidString] ?? Receipt()
        record.issue = "Couldn’t save sync metadata on this iPhone."
        receipts[id.uuidString] = record
    }
    func recorded(_ id: UUID) {
        guard bucket != nil else { return }
        if receipts[id.uuidString] == nil { receipts[id.uuidString] = Receipt() }
        persist()
        resume()
    }
    // Original uploads can begin during reconstruction. Completion discovers the solved artifacts.
    func setProcessing(_ busy: Bool) { if !busy { resume() } }
    func resume() {
        guard let origin = CaptureBroker.origin, bucket != nil, connected, loop == nil, retry == nil else { return }
        loop = Task {
            var deferred = false
            for key in receipts.keys.sorted() {
                guard let id = UUID(uuidString: key) else { continue }
                for (name, file) in pending(id) {
                    guard connected, !Task.isCancelled else { break }
                    sending = id
                    do {
                        try await CaptureMovieUploader.upload(file: file, name: name, id: id, origin: origin)
                        receipts[key]?.saved.insert(name)
                        receipts[key]?.issue = nil
                        backoff = 5
                    } catch {
                        deferred = true
                        if let issue = error as? BenchmarkFailure { receipts[key]?.issue = issue.localizedDescription }
                        break
                    }
                    persist()
                }
                sending = nil
            }
            persist()
            loop = nil
            if deferred { scheduleRetry() }
            else if connected, pendingCount > 0 { resume() }
        }
    }
    private func scheduleRetry() {
        guard connected, retry == nil else { return }
        let delay = backoff
        backoff = min(backoff * 2, 300)
        retry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self else { return }
            self.retry = nil; self.resume()
        }
    }
    private func resetRetry() { retry?.cancel(); retry = nil; backoff = 5 }
    private func persist() {
        if let data = try? JSONEncoder().encode(receipts) { UserDefaults.standard.set(data, forKey: key) }
    }
}

struct SwingLibraryPanel: View {
    @ObservedObject var model: BenchmarkModel
    @ObservedObject var backup: CaptureCloudBackup
    var onOpen: (SwingLibrary.Entry) -> Void
    @State private var showStatus = false

    var body: some View {
        SwingLibraryView(entries: model.libraryEntries, isLoading: model.libraryLoading, message: model.libraryMessage,
                         onOpen: onOpen, backupStatus: backup.status,
                         onConfigureBackup: backup.bucket == nil ? nil : { showStatus = true },
                         thumbnailURL: { entry in
                             guard entry.hasVideo else { return nil }
                             if entry.source == .camera { return SwingLibrary.cameraMovieURL(for: entry) }
                             return model.samples.first { $0.id == entry.sampleID && $0.sha256 == entry.sampleSHA256 }?.url
                         })
            .task { backup.resume(); await model.refreshLibrary() }
            .sheet(isPresented: $showStatus) {
                NavigationStack {
                    Form {
                        Text("Camera recordings sync to private Mets storage. Successful swings also sync their tracking, 3D motion and match scores.")
                            .accessibilityIdentifier("cameraBackupSummary")
                        LabeledContent("Captures waiting", value: String(backup.pendingCount))
                    }
                    .navigationTitle("Sync status")
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showStatus = false } } }
                }
            }
    }
}
