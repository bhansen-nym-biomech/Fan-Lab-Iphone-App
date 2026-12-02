import SwiftUI
import AVFoundation
import AVKit
import QuartzCore

@main
struct OpenSideBenchmarkApp: App {
    init() {
        // A sideload may provision the local replay profile once. Later launches honor edits.
        let args = ProcessInfo.processInfo.arguments
        if UserDefaults.standard.object(forKey: "swingMatchUsername") == nil,
           let flag = args.firstIndex(of: "-initial-username"), flag + 1 < args.count {
            let username = args[flag + 1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !username.isEmpty, !username.hasPrefix("-") {
                UserDefaults.standard.set(username, forKey: "swingMatchUsername")
            }
        }
    }

    var body: some Scene { WindowGroup { BenchmarkScreen().preferredColorScheme(.dark) } }
}

enum SwingInputMode: String, CaseIterable {
    case camera = "Camera"
    case filmRoom = "Film Room"
}

enum SwingPlaybackPage {
    case capture, replay, soloReplay, matching
}

struct PresentedSwingMatch: Identifiable {
    let id: UUID
    let swing: BenchmarkCompletion
    let match: MetsMatchResult
}

// Accessed on the same serial worker as inference. Keep the roster warm across takes.
private final class OfflineMatcher {
    private var library: MetsMatchLibrary?
    func result(for embedding: [Float]) throws -> MetsMatchResult {
        if library == nil { library = try MetsMatchLibrary.load() }
        guard let library else { throw BenchmarkFailure("The Mets swing library is unavailable.") }
        return try library.match(embedding: embedding)
    }
}

@MainActor
final class BenchmarkModel: ObservableObject {
    @Published var status = ""
    @Published var completion: BenchmarkCompletion?
    @Published var busy = false
    @Published var captureVisible = false
    @Published var time = 0.0
    @Published var playing = false
    @Published var report = ""
    @Published var frameCount = 120
    @Published var samples: [FilmRoomSample] = []
    @Published var selectedSample: FilmRoomSample?
    @Published var preview: AVPlayer?
    @Published var showingSampleCapture = false
    @Published var progress: Double?
    @Published var diagnosticsAvailable = false
    @Published var fixturesAvailable = false
    var hasSavedInputs: Bool { !samples.isEmpty || fixturesAvailable || diagnosticsAvailable }
    @Published var inputMode = SwingInputMode.camera
    @Published var cameraSide = "R"
    @Published var preparingPreview = false
    @Published var finishedSwing: UUID?
    @Published var playbackPage = SwingPlaybackPage.capture
    @Published var reel: PresentedSwingMatch?
    @Published var loadingMatch = false
    @Published var matchingAvailable = false
    @Published var matchError: String?
    @Published var libraryEntries: [SwingLibrary.Entry] = []
    @Published var libraryLoading = false
    @Published var libraryMessage: String?
    @Published private(set) var archiveRelease: String?
    let cloudBackup = CaptureCloudBackup()
    var canMatchCurrentSwing: Bool {
        matchingAvailable && (archiveRelease == nil || archiveRelease == configuration?.packageRelease)
    }
    private let matcher = OfflineMatcher()
    private var matchRequest = UUID()
    @Published var cameraPermission = AVCaptureDevice.authorizationStatus(for: .video)
    private var runningSample: FilmRoomSample?
    private var samplePlaybackEnd: Double?
    let capture = BenchmarkCapture()
    private let pipeline = BenchmarkPipeline()
    private let worker = DispatchQueue(label: "fanlab.benchmark.inference", qos: .userInitiated)
    private var runID = UUID()
    private var reported = false
    private var first3DRequestedAt: Double?
    private var backgrounded = false
    private var thermalStart = 0
    private var automaticRuns = 1
    private var automaticMode: String?
    private var automationStarting = false
    private var launchHandled = false
    private var previewGeneration = 0
    private var configuration: BenchmarkConfiguration?

    func startLaunch() {
        guard !launchHandled else { return }; launchHandled = true
        UIApplication.shared.isIdleTimerDisabled = true
        do {
            configuration = try .load()
            matchingAvailable = configuration?.matchLibraryManifestSHA256 != nil
            diagnosticsAvailable = configuration?.videoName != nil
            fixturesAvailable = configuration?.fixtureDirectory != nil
            cameraSide = configuration?.battingSide ?? "R"
            samples = try FilmRoomSample.load()
            if let first = samples.first { select(first, activateFilmRoom: false) }
        } catch { status = error.localizedDescription; return }
        if let release = configuration?.packageRelease {
            let catalog = samples
            Task {
                do { try await work { try SwingLibrary.importLastSwingIfNeeded(packageRelease: release, samples: catalog) } }
                catch { libraryMessage = "Couldn’t import the last saved swing. \(error.localizedDescription)" }
            }
        }
        cloudBackup.resume()
        func argument(_ key: String) -> String? {
            let args = ProcessInfo.processInfo.arguments
            guard let i = args.firstIndex(of: key), i+1 < args.count else { return nil }; return args[i+1]
        }
        if let n = argument("-frames").flatMap(Int.init), [60,120].contains(n) { frameCount = n }
        if ProcessInfo.processInfo.arguments.contains("-last-swing") {
            openSavedSwing()
            return
        }
        automaticRuns = min(10, max(1, argument("-runs").flatMap(Int.init) ?? 1))
        let sampleID = argument("-sample")
        if let sampleID {
            guard let sample = samples.first(where: { $0.id == sampleID }) else {
                status = "Unknown Film Room sample: \(sampleID)"; writeFailure(status); return
            }
            select(sample)
        }
        if let mode = argument("-benchmark") ?? (sampleID == nil ? nil : "sample"),
           ["video", "camera", "fixture-1", "fixture-2", "sample"].contains(mode) {
            inputMode = mode == "camera" ? .camera : .filmRoom
            automaticMode = mode
            automationStarting = true
            Task {
                while UIApplication.shared.applicationState != .active { try? await Task.sleep(for: .milliseconds(100)) }
                self.automationStarting = false
                self.run(mode)
            }
        } else { preparePreview() }
    }

    func select(_ sample: FilmRoomSample, activateFilmRoom: Bool = true) {
        guard !busy else { return }
        cancelMatch()
        finishedSwing = nil
        if activateFilmRoom { switchInput(.filmRoom) }
        preview?.pause()
        playing = false; completion = nil; report = ""; status = ""; progress = nil
        selectedSample = sample
        let player = AVPlayer(url: sample.url)
        player.isMuted = true
        preview = player
    }

    func switchInput(_ next: SwingInputMode) {
        guard !busy else { return }
        cancelMatch()
        finishedSwing = nil
        inputMode = next
        preview?.pause()
        playing = false; completion = nil; report = ""; status = ""; progress = nil
        if next == .camera { preparePreview() }
        else { stopPreview() }
    }

    private func stopPreview() {
        previewGeneration += 1
        captureVisible = false
        capture.stop()
    }

    func preparePreview(requestPermission: Bool = false) {
        guard inputMode == .camera, !busy, !captureVisible, !preparingPreview, !automationStarting, completion == nil,
              UIApplication.shared.applicationState == .active else { return }
        cameraPermission = AVCaptureDevice.authorizationStatus(for: .video)
        guard cameraPermission == .authorized || (cameraPermission == .notDetermined && requestPermission) else { return }
        preparingPreview = true
        let generation = previewGeneration
        Task {
            defer {
                self.preparingPreview = false
                self.cameraPermission = AVCaptureDevice.authorizationStatus(for: .video)
                if generation != previewGeneration { preparePreview() }
            }
            do {
                try await capture.prepare()
                if generation == previewGeneration && inputMode == .camera && !busy && completion == nil && UIApplication.shared.applicationState == .active {
                    captureVisible = true
                } else { capture.stop() }
            } catch {
                capture.stop()
                if inputMode == .camera && !busy { status = error.localizedDescription }
            }
        }
    }

    private func playSampleTake(_ sample: FilmRoomSample) async throws {
        guard let player = preview, let item = player.currentItem else { throw BenchmarkFailure("Sample video unavailable") }
        showingSampleCapture = true
        defer { player.pause(); showingSampleCapture = false }
        status = "Playing the sample swing…"
        let duration = try await item.asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw BenchmarkFailure("Sample has no playable duration") }
        await player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        player.play()
        let deadline = CACurrentMediaTime() + duration + 15
        while player.currentTime().seconds < max(0.001, duration - 0.015) {
            if item.status == .failed { throw item.error ?? BenchmarkFailure("Could not play \(sample.title)") }
            guard CACurrentMediaTime() < deadline else { throw BenchmarkFailure("Sample playback timed out. Try running the swing again.") }
            try await Task.sleep(for: .milliseconds(70))
        }
    }

    func visibilityChanged(_ active: Bool) {
        if active { cloudBackup.resume() }
        if !active && (busy || (completion != nil && !reported)) { backgrounded = true }
        if busy { return }
        guard launchHandled, inputMode == .camera else { return }
        if active { preparePreview() }
        else { stopPreview() }
    }

    private func work<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            worker.async { do { continuation.resume(returning: try body()) } catch { continuation.resume(throwing: error) } }
        }
    }

    func refreshLibrary() async {
        libraryLoading = true
        defer { libraryLoading = false }
        do { libraryEntries = try await work { try SwingLibrary.list() } }
        catch { libraryMessage = "Couldn’t load the swing library. \(error.localizedDescription)" }
    }

    func openSavedSwing(_ entry: SwingLibrary.Entry? = nil) {
        guard !busy, let config = configuration else { return }
        cancelMatch()
        finishedSwing = nil
        preview?.pause()
        stopPreview()
        playing = false
        busy = true
        status = "Opening saved swing…"
        let id = UUID()
        runID = id
        Task {
            do {
                let catalog = samples
                let (saved, input): (BenchmarkCompletion, SwingInputMode) = try await work {
                    if let entry {
                        return (try SwingLibrary.load(entry, samples: catalog), entry.source == .camera ? .camera : .filmRoom)
                    }
                    return try SavedReelSwing.load(release: config.packageRelease)
                }
                guard id == runID else { return }
                archiveRelease = entry?.packageRelease
                inputMode = input
                if let sample = samples.first(where: { $0.file == saved.source }) { selectedSample = sample }
                reported = true
                completion = saved
                time = 0; busy = false; playing = true; status = ""; report = ""
                finishedSwing = id
                playbackPage = .replay
            } catch {
                busy = false
                status = "Couldn’t open the saved swing."
                matchError = error.localizedDescription
                preparePreview()
            }
        }
    }

    func cancelMatch() {
        matchRequest = UUID()
        reel = nil
        loadingMatch = false
        matchError = nil
        playbackPage = .capture
    }

    func showMatch() {
        guard canMatchCurrentSwing, let swing = completion, finishedSwing != nil, !busy, !loadingMatch, reel == nil else { return }
        let id = UUID(), engine = matcher
        matchRequest = id
        matchError = nil
        loadingMatch = true
        playbackPage = .matching
        Task {
            do {
                let result = try await work { try engine.result(for: swing.motion.embedding) }
                guard id == matchRequest, completion?.origin == swing.origin else { return }
                playing = false
                loadingMatch = false
                reel = PresentedSwingMatch(id: id, swing: swing, match: result)
                let row: [String: Any] = ["source": swing.source, "battingSide": swing.battingSide,
                    "playerID": result.winner.playerID, "referenceID": result.winner.id,
                    "name": result.winner.name, "referenceSide": result.winner.side,
                    "percent": result.percent, "cosine": result.cosine, "packageRelease": configuration?.packageRelease ?? ""]
                if let data = try? JSONSerialization.data(withJSONObject: row, options: [.prettyPrinted, .sortedKeys]) {
                    try? data.write(to: SavedReelSwing.directory.appendingPathComponent("latest-match.json"), options: .atomic)
                }
            } catch {
                guard id == matchRequest else { return }
                loadingMatch = false
                matchError = error.localizedDescription
            }
        }
    }

    func returnToSoloReplay() {
        cancelMatch()
        playbackPage = .soloReplay
    }

    func run(_ mode: String) {
        guard !busy else { return }
        let sample = mode == "sample" ? selectedSample : nil
        if mode == "sample", sample == nil { status = "Choose a Film Room swing first."; return }
        if mode == "camera" && preparingPreview { return }
        cancelMatch()
        finishedSwing = nil
        if mode != "camera" && inputMode == .camera { switchInput(.filmRoom) }
        preview?.pause()
        busy = true; playing = false; completion = nil; reported = false
        archiveRelease = nil
        first3DRequestedAt = nil
        progress = nil; runningSample = sample; samplePlaybackEnd = nil
        backgrounded = UIApplication.shared.applicationState != .active
        time = 0; report = ""; runID = UUID(); thermalStart = ProcessInfo.processInfo.thermalState.rawValue
        let id = runID, count = sample?.frameCount ?? frameCount, engine = pipeline, liveSide = cameraSide
        let capturedAt = Date()
        cloudBackup.setProcessing(true)
        Task {
            defer { cloudBackup.setProcessing(false) }
            do {
                let config = try configuration ?? .load()
                var captured: CapturedBenchmark?
                var initialLoad = 0.0
                if let sample {
                    try await playSampleTake(sample)
                    samplePlaybackEnd = CACurrentMediaTime()
                } else if mode == "camera" {
                    status = "Loading detector models before capture…"
                    initialLoad = try await work { try engine.load() }
                    if !captureVisible { try await capture.prepare(); captureVisible = true }
                    try await capture.prepareRecording()
                    cameraPermission = AVCaptureDevice.authorizationStatus(for: .video)
                    status = "Hold landscape: TOP of phone to your LEFT • one hitter in frame"
                    try await Task.sleep(for: .seconds(2))
                    for n in (1...3).reversed() { status = "\(n)"; try await Task.sleep(for: .seconds(1)) }
                    status = "Swing • recording \(count) frames"
                    let take = try await capture.capture(count: count)
                    captured = take
                    do {
                        let original = try await work { try SwingLibrary.preserveCameraMovie(id: id, from: take.url) }
                        captured = CapturedBenchmark(url: original, lastFrameArrival: take.lastFrameArrival,
                                                     fileReady: take.fileReady, duration: take.duration,
                                                     droppedFrames: take.droppedFrames)
                        cloudBackup.recorded(id)
                    } catch {
                        libraryMessage = "Couldn’t preserve the original camera clip. \(error.localizedDescription)"
                    }
                    captureVisible = false
                }
                status = mode.hasPrefix("fixture") ? "Reconstructing saved 2D fixture…" : "Tracking body and bat…"
                let input = captured
                let update: ((Int, Int) -> Void)? = sample == nil ? nil : { [weak self] frame, total in
                    DispatchQueue.main.async {
                        guard let self, self.runID == id, self.busy, self.completion == nil else { return }
                        self.progress = Double(frame) / Double(total)
                        self.status = frame < total ? "Tracking body and bat · \(frame) / \(total)" : "Reconstructing the 3D swing…"
                    }
                }
                var result = try await work {
                    if mode.hasPrefix("fixture-") { return try engine.fixture(String(mode.dropFirst(8))) }
                    let url: URL
                    if let sample { url = sample.url }
                    else if let input { url = input.url }
                    else {
                        guard let name = config.videoName, let bundled = Bundle.main.url(forResource: name, withExtension: nil) else {
                            throw BenchmarkFailure("Regenerate with --video /path/to/private-swing.mov to test the full pipeline")
                        }
                        url = bundled
                    }
                    let side = mode == "camera" ? liveSide : (sample?.side ?? config.battingSide)
                    return try engine.video(url: url, count: count, side: side,
                                            capture: input, sample: sample, onProgress: update)
                }
                if mode == "camera" { result.metrics["detector_constructor_load_seconds"] = initialLoad }
                if let ended = samplePlaybackEnd, let elapsed = result.metrics["input_to_reconstruction_seconds"] {
                    result.metrics["sample_playback_end_to_reconstruction_seconds"] = result.origin + elapsed - ended
                }
                guard id == runID else { return }
                if mode == "camera" || (sample != nil && automaticMode == nil) {
                    let processed = result
                    do {
                        let entry = try await work {
                            try SwingLibrary.save(id: id, capturedAt: capturedAt, swing: processed,
                                                  sample: sample, packageRelease: config.packageRelease)
                        }
                        libraryEntries.insert(entry, at: 0)
                        libraryMessage = nil
                        if mode == "camera" { cloudBackup.recorded(id) }
                    } catch {
                        libraryMessage = "This swing could not be saved. \(error.localizedDescription)"
                    }
                }
                completion = result
                if automaticRuns <= 1 {
                    busy = false
                    finishedSwing = id
                    playbackPage = .replay
                }
                status = "Swing ready"
            } catch {
                captureVisible = false; capture.stop(); busy = false; progress = nil
                cameraPermission = AVCaptureDevice.authorizationStatus(for: .video)
                status = "Failed: \(error.localizedDescription)"
                writeFailure(status)
                if mode == "camera", cameraPermission == .authorized { preparePreview() }
            }
        }
    }

    func firstPresented(_ presented: Double, submitted: Double, callback: Double, origin: Double, rig: ReplayRig) {
        guard completion?.origin == origin else { return }
        finish(presented: presented, submitted: submitted, callback: callback, error: nil, rig: rig)
    }

    func awaitFirst3DFrame(origin: Double) {
        guard !reported, completion?.origin == origin, first3DRequestedAt == nil else { return }
        first3DRequestedAt = CACurrentMediaTime()
        Task {
            try? await Task.sleep(for: .seconds(15))
            if !self.reported, self.completion?.origin == origin {
                self.finish(presented: nil, submitted: nil, callback: CACurrentMediaTime(),
                            error: "No valid Metal presentation timestamp within 15 seconds of opening 3D replay")
            }
        }
    }

    private func finish(presented: Double?, submitted: Double?, callback: Double, error: String?, rig: ReplayRig? = nil) {
        guard !reported, let completion else { return }; reported = true
        let foreground = UIApplication.shared.applicationState == .active && !backgrounded
        var metrics = completion.metrics
        if let submitted { metrics["input_to_first_render_submission_seconds"] = submitted-completion.origin }
        let valid = presented.map { $0 >= completion.origin && $0 <= callback } == true && foreground && error == nil
        if valid, let presented { metrics["input_to_first_visible_3d_seconds"] = presented-completion.origin }
        if valid, let presented, let requested = first3DRequestedAt, presented >= requested {
            metrics["replay_3d_open_to_first_visible_seconds"] = presented - requested
        }
        if valid, let presented, let samplePlaybackEnd {
            metrics["sample_playback_end_to_first_visible_3d_seconds"] = presented - samplePlaybackEnd
        }
        #if targetEnvironment(simulator)
        let platform = "iOS Simulator (not physical iPhone latency)"
        if let submitted { metrics["input_to_gpu_completion_callback_seconds"] = callback-completion.origin; metrics["render_submission_to_gpu_callback_seconds"] = callback-submitted }
        #else
        let platform = "physical iOS device"
        metrics["input_to_presentation_callback_seconds"] = callback-completion.origin
        #endif
        var payload: [String: Any] = [
            "appVersion": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            "appBuild": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
            "bundleID": Bundle.main.bundleIdentifier ?? "",
            "schemaVersion": 1, "runID": runID.uuidString, "createdAt": ISO8601DateFormatter().string(from: Date()),
            "platform": platform, "deviceModel": UIDevice.current.model, "os": UIDevice.current.systemVersion,
            "mode": completion.mode, "source": completion.source, "frameCount": completion.frameCount,
            "warmth": completion.warmth, "outputPoses": completion.motion.time_seconds.count,
            "embeddingValues": completion.motion.embedding.count, "metrics": metrics,
            "visibleMeasurementValid": valid, "foregroundThroughout": foreground,
            "thermalStateAtStart": thermalStart, "thermalStateAtEnd": ProcessInfo.processInfo.thermalState.rawValue,
            "lowPowerMode": ProcessInfo.processInfo.isLowPowerModeEnabled,
            "renderer": "Open Side SceneKit replay via Metal",
            "firstRenderedRig": rig?.rawValue ?? "unverified",
            "replayBattingSide": completion.battingSide,
            "stockRedshiftReloadPerSwing": true,
            "boundary": completion.mode == "live-camera-end-of-input" ? "last accepted camera frame delegate entry; includes writer finalization, decode, all tracking, 3D and presentation" :
                completion.mode == "saved-video-postcapture-proxy" ? "before opening saved video; excludes original capture and file finalization" : "saved 2D observations ready; excludes camera, decoding, detectors",
            "error": error ?? (foreground ? (valid ? "" : "No drawable presentation timestamp; GPU completion only on Simulator") : "App was not foreground throughout; latency invalid")]
        var system = utsname(); uname(&system)
        let machineCapacity = MemoryLayout.size(ofValue: system.machine)
        payload["hardwareIdentifier"] = withUnsafePointer(to: &system.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: machineCapacity) { String(cString: $0) }
        }
        if let configURL = try? resource("benchmark-config", "json"), let configData = try? Data(contentsOf: configURL),
           let provenance = try? JSONSerialization.jsonObject(with: configData) { payload["buildProvenance"] = provenance }
        if let config = configuration {
            payload["packageRelease"] = config.packageRelease
            payload["packageManifestSHA256"] = config.packageManifestSHA256
        }
        if let sample = runningSample {
            payload["sampleID"] = sample.id
            payload["sampleTitle"] = sample.title
            payload["sampleVideoSHA256"] = sample.sha256
            payload["sampleBattingSide"] = sample.side
        }
        if completion.mode == "live-camera-end-of-input" { payload["cameraBattingSide"] = cameraSide }
        do {
            let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("OpenSide")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let motionData = try JSONEncoder().encode(completion.motion)
            payload["motionSHA256"] = SavedReelSwing.digest(motionData)
            if ProcessInfo.processInfo.arguments.contains("-audit-output"), let replay = completion.videoReplay {
                let audit = replay.frames.map { frame in
                    TrackingAuditFrame(pts: frame.presentationSeconds, joints: frame.joints,
                                       tip: frame.bat?.tip, knob: frame.bat?.knob)
                }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let tracking = try encoder.encode(audit)
                let motion = try encoder.encode(completion.motion)
                payload["trackingAuditSHA256"] = SavedReelSwing.digest(tracking)
                payload["canonicalMotionSHA256"] = SavedReelSwing.digest(motion)
                try tracking.write(to: directory.appendingPathComponent("\(runID).tracking.json"), options: .atomic)
                try motion.write(to: directory.appendingPathComponent("\(runID).motion.json"), options: .atomic)
            }
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])
            try data.write(to: directory.appendingPathComponent("\(runID).json"), options: .atomic)
            try data.write(to: directory.appendingPathComponent("latest.json"), options: .atomic)
            try motionData.write(to: directory.appendingPathComponent("latest-motion.json"), options: .atomic)
            try data.write(to: directory.appendingPathComponent("last-success.json"), options: .atomic)
            print("BENCHMARK_RESULT " + String(decoding: data, as: UTF8.self))
            if let delay = metrics["sample_playback_end_to_first_visible_3d_seconds"] {
                report = String(format: "After clip ended · %.2f s to 3D", delay)
            } else {
                report = valid ? String(format: "%.3f s to visible 3D • %@", metrics["input_to_first_visible_3d_seconds"]!, platform) : "Presentation timing unavailable/invalid • see report"
            }
            status = "\(completion.frameCount) frames → \(completion.motion.time_seconds.count) poses • \(completion.warmth)"
        } catch { status = "Report write failed: \(error.localizedDescription)" }
        busy = false; playing = true
        if automaticRuns > 1, let mode = automaticMode {
            automaticRuns -= 1
            Task { try? await Task.sleep(for: .seconds(2)); self.run(mode) }
        }
    }

    private func writeFailure(_ message: String) {
        let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("OpenSide")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try? JSONSerialization.data(withJSONObject: ["error": message, "visibleMeasurementValid": false, "runID": runID.uuidString], options: .prettyPrinted)
        try? data?.write(to: directory.appendingPathComponent("latest.json"), options: .atomic)
        print("BENCHMARK_FAILURE \(message)")
    }
}

struct BenchmarkScreen: View {
    @StateObject private var model = BenchmarkModel()
    @Environment(\.scenePhase) private var phase
    @State private var showLibrary = false
    @State private var showSavedSwings = false
    @State private var showPrivacy = false
    @AppStorage("swingMatchEnabled") private var swingMatchEnabled = true
    @AppStorage("swingMatchUsername") private var swingMatchUsername = ""
    @State private var usernameDraft = ""
    @State private var editingUsername = false
    @State private var replayRig: ReplayRig = {
        let args = ProcessInfo.processInfo.arguments
        if let index = args.firstIndex(of: "-rig"), index + 1 < args.count,
           let rig = ReplayRig(rawValue: args[index + 1]) { return rig }
        return .metsMan
    }()
    @State private var resetViewID = 0

    var body: some View {
        Group {
            if let swing = model.completion, model.playbackPage != .capture {
                playback(swing)
            } else {
                captureScreen
            }
        }
        .onAppear { model.startLaunch() }
        .onChange(of: phase) { _, phase in model.visibilityChanged(phase == .active) }
    }

    @ViewBuilder private func playback(_ swing: BenchmarkCompletion) -> some View {
        if model.playbackPage == .matching {
            if let entry = model.reel {
                MatchReelView(motion: entry.swing.motion, battingSide: entry.swing.battingSide,
                              match: entry.match, username: swingMatchUsername,
                              onBack: model.returnToSoloReplay, onComplete: model.cancelMatch)
            } else {
                VStack(spacing: 16) {
                    if let error = model.matchError {
                        Text(error)
                        Button("Try Swing Match again") { model.showMatch() }
                    } else {
                        ProgressView("Finding your Met…")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.ignoresSafeArea())
                .preferredColorScheme(.dark)
                .overlay(alignment: .topLeading) {
                    MatchStoryBackButton(action: model.returnToSoloReplay)
                        .padding(.leading, 8).padding(.top, 12)
                }
            }
        } else {
            SwingReplayIntro(swing: swing, rig: replayRig,
                             matchingEnabled: swingMatchEnabled && model.canMatchCurrentSwing,
                             startAt3D: model.playbackPage == .soloReplay,
                             onSceneReadyToRender: { model.awaitFirst3DFrame(origin: swing.origin) },
                             onFirst3D: { presented, submitted, callback, rig in
                                 model.firstPresented(presented, submitted: submitted, callback: callback,
                                                      origin: swing.origin, rig: rig)
                             }, onFinish: {
                                 if swingMatchEnabled && model.canMatchCurrentSwing { model.showMatch() }
                                 else { model.cancelMatch() }
                             }, onClose: { model.cancelMatch() })
                .id(swing.origin)
        }
    }

    private var captureScreen: some View {
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Open Side")
                        .font(.headline)
                    Spacer()
                    if model.hasSavedInputs {
                        HStack(spacing: 2) {
                            modeButton(.camera)
                            modeButton(.filmRoom)
                        }.padding(3)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                            .frame(maxWidth: 240).disabled(model.busy)
                    }
                    Spacer()
                    Button {
                        showSavedSwings = true
                    } label: {
                        Label("Library", systemImage: "rectangle.stack").fixedSize()
                    }
                    .accessibilityIdentifier("swingLibraryButton").disabled(model.busy)
                    if model.matchingAvailable {
                        HStack(spacing: 6) {
                            Text("Swing Match").font(.subheadline.weight(.semibold))
                                .frame(minHeight: 40).contentShape(Rectangle())
                                .onTapGesture { swingMatchEnabled.toggle() }.accessibilityHidden(true)
                            Toggle("Swing Match", isOn: $swingMatchEnabled)
                                .labelsHidden().toggleStyle(.switch).accessibilityLabel("Swing Match")
                                .accessibilityIdentifier("swingMatchToggle")
                        }.fixedSize()
                    }
                    benchmarkMenu.disabled(model.busy)
                }
                if geometry.size.width > geometry.size.height {
                    HStack(spacing: 20) {
                        media.frame(maxWidth: .infinity, maxHeight: .infinity)
                        ScrollView { actions }.frame(width: min(265, geometry.size.width * 0.36))
                    }
                } else {
                    media.frame(maxWidth: .infinity, maxHeight: .infinity)
                    actions
                    Spacer(minLength: 0)
                }
            }.padding(16)
        }
            .tint(.cyan)
            .sheet(isPresented: $showLibrary) { sampleLibrary }
            .sheet(isPresented: $showSavedSwings) {
                SwingLibraryPanel(model: model, backup: model.cloudBackup) { entry in
                    showSavedSwings = false
                    model.openSavedSwing(entry)
                }
            }
            .sheet(isPresented: $showPrivacy) {
                NavigationStack {
                    List {
                        Section("On this iPhone") {
                            Text("Camera footage, tracking and player matching are processed on this iPhone. Library keeps camera videos and processed swings for replay. Your display name and timing reports stay on this iPhone.")
                        }
                        Section("Optional camera backup") {
                            Text("With upload access from Mets staff, you can send individual camera clips or enable automatic backup in Library. Only original camera videos and clip identifiers are sent to private Google Cloud storage for Mets staff. To stop future automatic uploads, turn off Cloud backup in Library. For a cloud deletion request, contact bhansen@nymets.com with your clip’s date or reference.")
                        }
                        Section("TestFlight feedback") {
                            Text("Apple provides TestFlight testing and crash information to the developer. When you send feedback, you choose what to include. A screenshot can show your swing or username.")
                        }
                        if let policyURL = URL(string: "https://storage.googleapis.com/mets-p-cc034-baseball-systems-7line-public/metsmocap/privacy.html") {
                            Link("Read the full privacy policy", destination: policyURL)
                                .accessibilityIdentifier("fullPrivacyPolicyLink")
                        }
                    }
                    .navigationTitle("Privacy")
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showPrivacy = false } } }
                }
            }
            .alert("Swing Match", isPresented: Binding(get: { model.matchError != nil },
                        set: { if !$0 { model.matchError = nil } })) {
                Button("OK") { model.matchError = nil }
            } message: { Text(model.matchError ?? "") }
            .alert("Edit username", isPresented: $editingUsername) {
                TextField("Username", text: $usernameDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("swingMatchUsernameField")
                Button("Cancel", role: .cancel) {}
                Button("Save") {
                    swingMatchUsername = usernameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            } message: {
                Text("This name appears beside your swing on this phone.")
            }
    }

    private func modeButton(_ mode: SwingInputMode) -> some View {
        let selected = model.inputMode == mode
        return Button {
            if !selected { model.switchInput(mode) }
        } label: {
            Text(mode.rawValue).font(.subheadline.weight(.semibold))
                .foregroundStyle(selected ? Color.black : Color.primary)
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(selected ? Color.cyan : .clear, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(mode == .camera ? "cameraModeButton" : "filmRoomModeButton")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var benchmarkMenu: some View {
        Menu {
            Button("Privacy", systemImage: "hand.raised") { showPrivacy = true }
            if model.matchingAvailable {
                Button("Edit username", systemImage: "person.circle") {
                    usernameDraft = swingMatchUsername
                    editingUsername = true
                }
            }
            if SavedReelSwing.isAvailable {
                Button("Open last swing", systemImage: "arrow.counterclockwise") { model.openSavedSwing() }
            }
            Picker("Benchmark video frames", selection: $model.frameCount) {
                Text("60 frames").tag(60)
                Text("120 frames").tag(120)
            }
            if model.diagnosticsAvailable { Button("Run bundled benchmark video") { model.run("video") } }
            if model.fixturesAvailable {
                Menu("2D reconstruction fixtures") {
                    Button("Run fixture 1") { model.run("fixture-1") }
                    Button("Run fixture 2") { model.run("fixture-2") }
                }
            }
        } label: { Image(systemName: "ellipsis.circle").font(.title3) }
        .accessibilityLabel("Benchmark diagnostics")
    }

    @ViewBuilder private var media: some View {
        if model.captureVisible {
            BenchmarkPreview(session: model.capture.session)
        } else if let result = model.completion {
            BenchmarkScene(motion: result.motion, time: $model.time, playing: $model.playing, rig: replayRig, resetViewID: resetViewID, battingSide: result.battingSide) { presented, submitted, callback, renderedRig in
                model.firstPresented(presented, submitted: submitted, callback: callback, origin: result.origin, rig: renderedRig)
            }
            .id(result.origin)
            .onAppear { model.awaitFirst3DFrame(origin: result.origin) }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(alignment: .topTrailing) {
                Button { resetViewID += 1 } label: {
                    Label("Reset view", systemImage: "arrow.counterclockwise")
                        .font(.caption.weight(.semibold)).padding(.horizontal, 10).padding(.vertical, 7)
                        .background(.ultraThinMaterial, in: Capsule())
                }.buttonStyle(.plain).padding(8).accessibilityIdentifier("resetReplayView")
            }
        } else if model.inputMode == .camera {
            VStack(spacing: 10) {
                Image(systemName: "video").font(.largeTitle)
                Text(model.busy ? "Live swing" : "Camera preview").font(.headline)
                if model.preparingPreview { ProgressView() }
                else if !model.busy {
                    if model.cameraPermission == .denied || model.cameraPermission == .restricted {
                        Text("Allow camera access in Settings.").font(.subheadline)
                        if let settings = URL(string: UIApplication.openSettingsURLString) {
                            Link("Open Settings", destination: settings)
                        }
                    } else {
                        Button("Show camera preview", systemImage: "video.fill") { model.preparePreview(requestPermission: true) }
                            .buttonStyle(.bordered)
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
        } else if let player = model.preview {
            VideoPlayer(player: player)
                .id(model.selectedSample?.id)
                .allowsHitTesting(!model.busy)
                .clipShape(RoundedRectangle(cornerRadius: 12))
        } else {
            ContentUnavailableView("No Film Room clips", systemImage: "film", description: Text("Record a swing with the camera."))
        }
    }

    @ViewBuilder private var actions: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let result = model.completion {
                Text("3D replay").font(.title2.bold())
                Text(replayTitle(result)).font(.subheadline)
                Picker("Display model", selection: $replayRig) {
                    ForEach(ReplayRig.allCases, id: \.self) { option in
                        Text(option.rawValue).tag(option)
                    }
                }.pickerStyle(.segmented).accessibilityIdentifier("replayMeshPicker").disabled(model.busy)
                Text("Drag to rotate · Pinch to zoom").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button {
                        if model.time >= (result.motion.time_seconds.last ?? 0) { model.time = 0 }
                        model.playing.toggle()
                    } label: { Image(systemName: model.playing ? "pause.fill" : "play.fill").frame(minWidth: 28, minHeight: 36) }
                    .accessibilityLabel(model.playing ? "Pause 3D replay" : "Play 3D replay at quarter speed")
                    Slider(value: $model.time, in: 0...max(0.001, result.motion.time_seconds.last ?? 0)) {
                        if $0 { model.playing = false }
                    }.accessibilityLabel("3D replay position")
                    Text("¼×").font(.caption.monospacedDigit())
                }.disabled(model.busy)
                if !model.report.isEmpty { Text(model.report).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                if let message = model.libraryMessage { Text(message).font(.caption).foregroundStyle(.orange) }
                if model.canMatchCurrentSwing && swingMatchEnabled {
                    Button(model.loadingMatch ? "Finding your Met…" : "Play Swing Match", systemImage: "baseball") { model.showMatch() }
                        .disabled(model.busy || model.loadingMatch).accessibilityIdentifier("playSwingMatch")
                }
                if let sample = model.selectedSample, sample.file == result.source {
                    Button("Back to source video", systemImage: "play.rectangle") { model.select(sample) }
                        .disabled(model.busy)
                }
                if model.finishedSwing != nil {
                    Button("Watch swing replay", systemImage: "play.rectangle.fill") {
                        model.playbackPage = .replay
                    }.accessibilityIdentifier("watchSwingReplay")
                }
                Button(model.inputMode == .camera ? "Record another swing" : "Use phone camera", systemImage: "camera") { model.switchInput(.camera) }
                    .disabled(model.busy)
                if !model.samples.isEmpty {
                    Button("Choose another swing", systemImage: "film.stack") { model.switchInput(.filmRoom); showLibrary = true }
                        .disabled(model.busy)
                }
            } else if model.busy {
                Text(model.showingSampleCapture ? "Sample capture" : (model.captureVisible ? "Live capture" : "Processing swing")).font(.title2.bold())
                Text(model.status).font(.subheadline.monospacedDigit())
                if !model.showingSampleCapture && !model.captureVisible {
                    if let progress = model.progress { ProgressView(value: progress) }
                    else { ProgressView() }
                }
            } else if model.inputMode == .camera {
                Text("Record a swing").font(.title2.bold())
                Text("Hold the phone sideways, top to your left. Keep the hitter and bat in view.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Text("Hitter").font(.subheadline)
                    Picker("Batting side", selection: $model.cameraSide) {
                        Text("Left").tag("L"); Text("Right").tag("R")
                    }.pickerStyle(.segmented)
                }
                HStack {
                    Text("Frames").font(.subheadline)
                    Picker("Capture frames at 60 fps", selection: $model.frameCount) {
                        Text("60 · 1 s").tag(60); Text("120 · 2 s").tag(120)
                    }.pickerStyle(.segmented)
                }
                if !model.status.isEmpty { Text(model.status).font(.caption).foregroundStyle(.orange) }
                Button {
                    model.run("camera")
                } label: {
                    Label("Start countdown", systemImage: "timer").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).controlSize(.large)
                    .accessibilityIdentifier("startCameraCountdown")
                    .disabled(model.preparingPreview || model.cameraPermission == .denied || model.cameraPermission == .restricted)
            } else if let sample = model.selectedSample {
                Text(sample.title).font(.title2.bold())
                Text("\(sample.source) · \(sample.handedness) · \(sample.frameCount) frames")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button("Choose a clip", systemImage: "film.stack") { showLibrary = true }
                if !model.status.isEmpty { Text(model.status).font(.callout).foregroundStyle(.orange) }
                Button {
                    model.run("sample")
                } label: {
                    Label("Run sample swing", systemImage: "play.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large).accessibilityIdentifier("runSampleSwing")
            } else if !model.status.isEmpty {
                Text(model.status).font(.callout)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func replayTitle(_ result: BenchmarkCompletion) -> String {
        if let sample = model.samples.first(where: { $0.file == result.source }) {
            return "\(sample.title) · \(sample.handedness)"
        }
        return result.mode == "live-camera-end-of-input" ? "Live camera" : result.source
    }

    private var sampleLibrary: some View {
        NavigationStack {
            List(model.samples) { sample in
                Button {
                    model.select(sample)
                    showLibrary = false
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(sample.title).font(.headline).foregroundStyle(.primary)
                            Text("\(sample.source) · \(sample.handedness) · \(sample.durationSeconds, specifier: "%.1f") s")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if sample.id == model.selectedSample?.id { Image(systemName: "checkmark") }
                    }
                }
            }
            .navigationTitle("Film Room")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Camera", systemImage: "camera") { showLibrary = false; model.switchInput(.camera) } }
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { showLibrary = false } }
            }
        }.presentationDragIndicator(.visible)
    }
}

private struct BenchmarkPreview: UIViewRepresentable {
    let session: AVCaptureSession
    func makeUIView(context: Context) -> Preview {
        let view = Preview(); view.layerSession = session; return view
    }
    func updateUIView(_ view: Preview, context: Context) {}
    final class Preview: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var layerSession: AVCaptureSession? {
            get { (layer as? AVCaptureVideoPreviewLayer)?.session }
            set {
                let preview = layer as! AVCaptureVideoPreviewLayer
                preview.session = newValue; preview.videoGravity = .resizeAspect
                if let connection = preview.connection, connection.isVideoRotationAngleSupported(0) { connection.videoRotationAngle = 0 }
            }
        }
    }
}
