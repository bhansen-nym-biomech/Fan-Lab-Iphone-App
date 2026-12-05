import SwiftUI
import AVFoundation
import AVKit
import QuartzCore

@main
struct OpenSideBenchmarkApp: App {
    @UIApplicationDelegateAdaptor(CaptureBackgroundDelegate.self) private var captureBackgroundDelegate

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
    case library = "Library"
    case leaderboards = "Leaderboards"
}

private let cameraExposurePreferenceKey = "swingCameraExposure"
let cameraBrightnessChoices: [Float] = [0, -0.5, -1]

enum SwingPlaybackPage {
    case capture, replay, soloReplay, matching
}

struct PresentedSwingMatch: Identifiable {
    let id: UUID
    let swing: BenchmarkCompletion
    let match: MetsMatchResult
}

private struct ChallengeTurn {
    let target: MetsMatchPlayer
    let participant: ChallengeParticipant
    let practice: Bool
}

struct ScoredMetChallenge {
    let target: MetsMatchPlayer
    let participant: ChallengeParticipant
    let attempt: ChallengeAttempt
}

// Accessed on the same serial worker as inference. Keep the roster warm across takes.
private final class OfflineMatcher {
    private var library: MetsMatchLibrary?
    func catalog() throws -> MetsMatchLibrary {
        if library == nil { library = try MetsMatchLibrary.load() }
        guard let library else { throw BenchmarkFailure("The Mets swing library is unavailable.") }
        return library
    }
    func result(for embedding: [Float]) throws -> MetsMatchResult {
        try catalog().match(embedding: embedding)
    }
}

@MainActor
final class BenchmarkModel: ObservableObject {
    @Published var status = ""
    @Published var completion: BenchmarkCompletion?
    @Published var busy = false
    @Published var captureVisible = false
    @Published private(set) var cameraCue: CameraCaptureCue?
    private var countdownTask: Task<Void, Error>?
    @Published var time = 0.0
    @Published var playing = false
    @Published var report = ""
    @Published var frameCount = 120
    @Published var samples: [FilmRoomSample] = []
    @Published var selectedSample: FilmRoomSample?
    @Published var preview: AVPlayer?
    @Published var showingSampleCapture = false
    @Published var progress: Double?
    @Published private(set) var processingSwing: SwingProcessingPreview?
    @Published var diagnosticsAvailable = false
    @Published var fixturesAvailable = false
    @Published var inputMode = SwingInputMode.camera
    @Published var cameraSide = "R"
    @Published private(set) var cameraExposure: CameraExposureSettings = {
        guard let saved = UserDefaults.standard.dictionary(forKey: cameraExposurePreferenceKey),
              let value = saved["shutter"] as? NSNumber,
              let shutter = CameraShutterLimit(rawValue: value.intValue),
              let bias = (saved["bias"] as? NSNumber)?.floatValue, cameraBrightnessChoices.contains(bias) else {
            return CameraExposureSettings()
        }
        let savedISO = (saved["iso"] as? NSNumber).flatMap { CameraISO(rawValue: $0.intValue) } ?? .automatic
        return CameraExposureSettings(shutter: shutter, bias: bias, iso: shutter == .automatic ? .automatic : savedISO)
    }()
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
    let standings = FavoriteMetStandings()
    let competition = FavoriteMetCompetition(bearer: { try await CaptureDeviceIdentity.shared.bearer() })
    @Published private(set) var metCatalog: MetsMatchLibrary?
    @Published private(set) var catalogError: String?
    @Published private(set) var challengeTarget: MetsMatchPlayer?
    @Published private(set) var scoredChallenge: ScoredMetChallenge?
    @Published private(set) var challengeRetakeReason: String?
    private var challengeTurn: ChallengeTurn?
    private var loadingCatalog = false
    var lastBoardReferenceID: String? {
        get { UserDefaults.standard.string(forKey: "favoriteMetBoardReference") }
        set { UserDefaults.standard.set(newValue, forKey: "favoriteMetBoardReference") }
    }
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

    var simulatorCameraSample: FilmRoomSample? {
        #if targetEnvironment(simulator)
        let args = ProcessInfo.processInfo.arguments
        if let flag = args.firstIndex(of: "-simulate-camera"), flag + 1 < args.count {
            let id = args[flag + 1]
            return id == "auto" ? samples.first { $0.side == cameraSide && $0.frameCount == 120 } :
                                  samples.first { $0.id == id }
        }
        #endif
        return nil
    }

    func startLaunch() {
        guard !launchHandled else { return }; launchHandled = true
        capture.setExposure(cameraExposure)
        UIApplication.shared.isIdleTimerDisabled = true
        do {
            configuration = try .load()
            matchingAvailable = configuration?.matchLibraryManifestSHA256 != nil
            diagnosticsAvailable = configuration?.videoName != nil
            fixturesAvailable = configuration?.fixtureDirectory != nil
            let side = UserDefaults.standard.string(forKey: "swingCaptureSide")
            cameraSide = side.flatMap { ["L", "R"].contains($0) ? $0 : nil } ?? configuration?.battingSide ?? "R"
            applyCameraProfile()
            let frames = UserDefaults.standard.integer(forKey: "swingCaptureFrames")
            if [60, 120].contains(frames) { frameCount = frames }
            samples = try FilmRoomSample.load()
        } catch { status = error.localizedDescription; return }
        if let release = configuration?.packageRelease {
            let catalog = samples
            Task {
                do { try await work { try SwingLibrary.importLastSwingIfNeeded(packageRelease: release, samples: catalog) } }
                catch { libraryMessage = "Couldn’t import the last saved swing. \(error.localizedDescription)" }
            }
        }
        cloudBackup.resume()
        competition.resume()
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
            automaticMode = mode
            automationStarting = true
            Task {
                while UIApplication.shared.applicationState != .active { try? await Task.sleep(for: .milliseconds(100)) }
                self.automationStarting = false
                self.run(mode)
            }
        } else if matchingAvailable && ProcessInfo.processInfo.arguments.contains("-leaderboards") {
            switchInput(.leaderboards)
        } else { preparePreview() }
    }

    private func select(_ sample: FilmRoomSample) {
        guard !busy else { return }
        cancelMatch()
        finishedSwing = nil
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
        challengeTurn = nil
        if next == .leaderboards || next == .library { endChallenge() }
        preview?.pause()
        playing = false; completion = nil; report = ""; status = ""; progress = nil
        if next == .camera { applyCameraProfile(); preparePreview() }
        else { stopPreview() }
        if next == .leaderboards { loadMetCatalog() }
    }

    func loadMetCatalog() {
        guard !loadingCatalog, metCatalog == nil else { return }
        loadingCatalog = true
        catalogError = nil
        let engine = matcher
        Task {
            defer { loadingCatalog = false }
            do { metCatalog = try await work { try engine.catalog() } }
            catch { catalogError = error.localizedDescription }
        }
    }

    func startChallenge(_ target: MetsMatchPlayer) {
        guard !busy else { return }
        lastBoardReferenceID = target.id
        challengeTarget = target
        switchInput(.camera)
    }

    func endChallenge() {
        guard !busy else { return }
        challengeTarget = nil
        challengeTurn = nil
    }

    private func stopPreview() {
        previewGeneration += 1
        captureVisible = false
        capture.stop()
    }

    func setCameraExposure(shutter: CameraShutterLimit, bias: Float, iso: CameraISO) {
        guard !busy else { return }
        let gain: CameraISO = shutter == .automatic ? .automatic : iso
        cameraExposure = CameraExposureSettings(shutter: shutter, bias: bias, iso: gain)
        UserDefaults.standard.set(["shutter": shutter.rawValue, "bias": bias, "iso": gain.rawValue] as [String: Any],
                                  forKey: cameraExposurePreferenceKey)
        capture.setExposure(cameraExposure)
    }

    func applyCameraProfile() {
        guard !busy else { return }
        cameraSide = standings.currentParticipant?.cameraSide(fallback: cameraSide) ?? cameraSide
        prepareSimulatorPreview()
    }

    func setHitterSide(_ side: String) {
        guard !busy, ["L", "R"].contains(side) else { return }
        if let hand = standings.currentParticipant?.handedness, hand != .switchHitter, hand.rawValue != side { return }
        do { try standings.rememberSwitchSide(side) }
        catch { matchError = error.localizedDescription; return }
        cameraSide = side
        prepareSimulatorPreview()
        UserDefaults.standard.set(side, forKey: "swingCaptureSide")
    }

    func setCaptureFrameCount(_ frames: Int) {
        guard !busy, [60, 120].contains(frames) else { return }
        frameCount = frames
        UserDefaults.standard.set(frames, forKey: "swingCaptureFrames")
    }

    func preparePreview(requestPermission: Bool = false) {
        guard inputMode == .camera, !busy, !captureVisible, !preparingPreview, !automationStarting, completion == nil,
              UIApplication.shared.applicationState == .active else { return }
        if prepareSimulatorPreview() { return }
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

    @discardableResult private func prepareSimulatorPreview() -> Bool {
        guard let sample = simulatorCameraSample, inputMode == .camera, !busy, completion == nil else { return false }
        if (preview?.currentItem?.asset as? AVURLAsset)?.url != sample.url {
            preview = AVPlayer(url: sample.url)
            preview?.isMuted = true
        }
        preview?.seek(to: .zero)
        captureVisible = true
        return true
    }

    private func recordTake(count: Int, countdownSound: Bool) async throws -> CapturedBenchmark {
        if simulatorCameraSample == nil {
            capture.setExposure(cameraExposure)
            if !captureVisible { try await capture.prepare(); captureVisible = true }
            try await capture.prepareRecording()
            cameraPermission = AVCaptureDevice.authorizationStatus(for: .video)
        }
        guard UIApplication.shared.applicationState == .active else { throw CancellationError() }
        let sounds = countdownSound ? CameraCountdownSounds() : nil
        defer { sounds?.stop(); cameraCue = nil }
        try await countDown(sounds: sounds)
        let takeID = runID
        let recordingStarted: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, self.runID == takeID, self.cameraCue != nil, !self.backgrounded else { return }
            self.cameraCue = .recording
            sounds?.play(start: true)
        }
        let recordingStopped: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, self.runID == takeID else { return }
            self.cameraCue = nil
        }
        guard !backgrounded, UIApplication.shared.applicationState == .active else { throw CancellationError() }
        #if targetEnvironment(simulator)
        if let sample = simulatorCameraSample {
            let asset = AVURLAsset(url: sample.url)
            guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
                throw BenchmarkFailure("Could not open the simulator capture.")
            }
            let duration = min(try await asset.load(.duration).seconds, Double(count) / 60)
            guard !backgrounded, UIApplication.shared.applicationState == .active else { throw CancellationError() }
            recordingStarted()
            preview?.play()
            defer { preview?.pause() }
            try await Task.sleep(for: .seconds(duration))
            let arrival = CACurrentMediaTime()
            recordingStopped()
            guard !backgrounded else { throw CancellationError() }
            export.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: duration, preferredTimescale: 60000))
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("simulator-\(UUID()).mov")
            try await export.export(to: url, as: .mov)
            return CapturedBenchmark(url: url, lastFrameArrival: arrival, fileReady: CACurrentMediaTime(),
                                     duration: duration, droppedFrames: 0, exposureMetrics: ["simulated_capture": 1])
        }
        #endif
        if automaticMode != nil {
            recordingStarted()
            return try await capture.capture(count: count)
        }
        return try await capture.capture(count: count, onRecordingStarted: recordingStarted,
                                         onRecordingStopped: recordingStopped)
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
        if active {
            cloudBackup.resume()
            competition.resume()
        }
        if !active && (busy || (completion != nil && !reported)) { backgrounded = true }
        if !active {
            capture.cancelLightCues()
            cancelCameraCountdown()
            if cameraCue != nil {
                capture.stop()
                cameraCue = nil
                preview?.pause()
            }
        }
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
        endChallenge()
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
                        return (try SwingLibrary.load(entry, samples: catalog), .library)
                    }
                    return try SavedReelSwing.load(release: config.packageRelease)
                }
                guard id == runID else { return }
                archiveRelease = entry?.packageRelease
                if inputMode != .library { inputMode = input }
                if let sample = samples.first(where: { $0.file == saved.source }) { selectedSample = sample }
                reported = true
                if let entry, canMatchCurrentSwing, let attempt = standings.attempt(for: entry.id) {
                    let engine = matcher
                    let catalog = try await work { try engine.catalog() }
                    guard id == runID else { return }
                    let practice = entry.source == .filmRoom
                    if attempt.versionID == catalog.boardVersion(practice: practice),
                       let target = catalog.players.first(where: { $0.id == attempt.referenceID }),
                       let fan = standings.participants.first(where: { $0.id == attempt.participantID }) {
                        metCatalog = catalog
                        challengeTurn = ChallengeTurn(target: target, participant: fan, practice: practice)
                    }
                }
                completion = saved
                time = 0; busy = false; playing = true; status = ""; report = ""
                finishedSwing = entry?.id ?? id
                playbackPage = .replay
                if challengeTurn != nil { showMatch() }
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
        scoredChallenge = nil
        challengeRetakeReason = nil
        loadingMatch = false
        matchError = nil
        playbackPage = .capture
    }

    func completeMatch() {
        if inputMode == .camera {
            switchInput(.camera)
        } else {
            cancelMatch()
        }
    }

    func showMatch() {
        guard canMatchCurrentSwing, let swing = completion, let swingID = finishedSwing, !busy, !loadingMatch, reel == nil else { return }
        let id = UUID(), engine = matcher
        let turn = challengeTurn
        if turn != nil, standings.attempt(for: swingID) == nil,
           let reason = FavoriteMetTrackingQuality.retakeReason(for: swing.videoReplay) {
            challengeRetakeReason = reason
            playbackPage = .matching
            return
        }
        matchRequest = id
        matchError = nil
        loadingMatch = true
        playbackPage = .matching
        Task {
            do {
                let result = try await work { try engine.result(for: swing.motion.embedding) }
                guard id == matchRequest, completion?.origin == swing.origin else { return }
                if let turn {
                    guard let catalog = metCatalog else { throw BenchmarkFailure("Open the Mets leaderboard and try again.") }
                    let attempt: ChallengeAttempt
                    if let saved = standings.attempt(for: swingID) {
                        attempt = saved
                    } else {
                        attempt = try standings.record(swingID: swingID, participantID: turn.participant.id,
                            referenceID: turn.target.id, versionID: catalog.versionID, match: result,
                            practice: turn.practice, globalBoardPlayerID: turn.practice ? nil : turn.target.playerID)
                        if !turn.practice { competition.enqueue(attempt: attempt, nickname: turn.participant.name) }
                    }
                    scoredChallenge = ScoredMetChallenge(target: turn.target, participant: turn.participant,
                                                        attempt: attempt)
                }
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

    func cancelCameraCountdown() {
        countdownTask?.cancel()
    }

    private func countDown(sounds: CameraCountdownSounds?) async throws {
        let task = Task {
            cameraCue = .getReady
            try await Task.sleep(for: .seconds(2))
            for number in (1...3).reversed() {
                cameraCue = .countdown(number)
                sounds?.play()
                try await Task.sleep(for: .seconds(1))
            }
            try Task.checkCancellation()
        }
        countdownTask = task
        defer { countdownTask = nil }
        try await task.value
    }

    func run(_ mode: String, countdownSound: Bool = false) {
        guard !busy else { return }
        let sample = mode == "sample" ? selectedSample : nil
        if mode == "sample", sample == nil { status = "Choose a Film Room swing first."; return }
        if mode == "camera" && preparingPreview { return }
        cancelMatch()
        finishedSwing = nil
        challengeTurn = nil
        if let target = challengeTarget, mode == "camera" {
            guard let fan = standings.currentParticipant else {
                matchError = "Choose who’s up before starting this challenge."
                return
            }
            challengeTurn = ChallengeTurn(target: target, participant: fan, practice: false)
        }
        preview?.pause()
        busy = true; playing = false; completion = nil; reported = false
        archiveRelease = nil
        first3DRequestedAt = nil
        progress = nil; runningSample = sample; samplePlaybackEnd = nil
        processingSwing = nil
        backgrounded = UIApplication.shared.applicationState != .active
        time = 0; report = ""; runID = UUID(); thermalStart = ProcessInfo.processInfo.thermalState.rawValue
        let id = runID, count = sample?.frameCount ?? frameCount, engine = pipeline, liveSide = cameraSide
        let capturedNickname = mode == "camera" ?
            (standings.currentParticipant?.name ?? UserDefaults.standard.string(forKey: "swingMatchUsername") ?? "") : nil
        let capturedAt = Date()
        let targetReferenceID = challengeTurn?.target.id
        let analyticsMatcher = matcher
        cloudBackup.setProcessing(true)
        Task {
            defer { processingSwing = nil; cloudBackup.setProcessing(false) }
            do {
                let config = try configuration ?? .load()
                var captured: CapturedBenchmark?
                var initialLoad = 0.0
                if let sample {
                    try await playSampleTake(sample)
                    samplePlaybackEnd = CACurrentMediaTime()
                    if automaticMode == nil {
                        processingSwing = SwingProcessingPreview(url: sample.url, duration: sample.durationSeconds,
                            title: sample.title, phase: .tracking(frames: 0, total: count))
                    }
                } else if mode == "camera" {
                    status = "Loading detector models before capture…"
                    initialLoad = try await work { try engine.load() }
                    let take = try await recordTake(count: count, countdownSound: countdownSound)
                    cameraCue = nil
                    captureVisible = false
                    status = "Saving camera swing…"
                    captured = take
                    if automaticMode == nil {
                        processingSwing = SwingProcessingPreview(url: take.url, duration: take.duration,
                            title: "Your swing", phase: .savingCapture)
                    }
                    do {
                        let original = try await work { try SwingLibrary.preserveCameraMovie(id: id, from: take.url) }
                        captured = CapturedBenchmark(url: original, lastFrameArrival: take.lastFrameArrival,
                                                     fileReady: take.fileReady, duration: take.duration,
                                                     droppedFrames: take.droppedFrames, exposureMetrics: take.exposureMetrics)
                        cloudBackup.captured(id, side: liveSide, at: capturedAt)
                    } catch {
                        libraryMessage = "Couldn’t preserve the original camera clip. \(error.localizedDescription)"
                    }
                }
                status = mode.hasPrefix("fixture") ? "Reconstructing saved 2D fixture…" : "Tracking body and bat…"
                let input = captured
                processingSwing?.phase = .tracking(frames: 0, total: count)
                let update: ((SwingProcessingPhase) -> Void)? = processingSwing == nil && sample == nil ? nil : { [weak self] phase in
                    DispatchQueue.main.async {
                        guard let self, self.runID == id, self.busy, self.completion == nil else { return }
                        if let current = self.processingSwing {
                            if case .preparingReplay = current.phase { return }
                            self.processingSwing?.phase = phase
                        } else {
                            self.progress = phase.trackingFraction
                            self.status = phase.title
                        }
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
                if mode == "camera" {
                    result.metrics["detector_constructor_load_seconds"] = initialLoad
                    result.capturedNickname = capturedNickname
                }
                if let ended = samplePlaybackEnd, let elapsed = result.metrics["input_to_reconstruction_seconds"] {
                    result.metrics["sample_playback_end_to_reconstruction_seconds"] = result.origin + elapsed - ended
                }
                guard id == runID else { return }
                processingSwing?.phase = .preparingReplay(frames: result.frameCount)
                if mode == "camera" || (sample != nil && automaticMode == nil) {
                    let processed = result
                    do {
                        let entry = try await work {
                            try SwingLibrary.save(id: id, capturedAt: capturedAt, swing: processed,
                                                  sample: sample, packageRelease: config.packageRelease,
                                                  targetReferenceID: targetReferenceID,
                                                  matchLibrary: mode == "camera" ? (try? analyticsMatcher.catalog()) : nil)
                        }
                        libraryEntries.insert(entry, at: 0)
                        libraryMessage = nil
                        if mode == "camera" { cloudBackup.recorded(id) }
                    } catch {
                        libraryMessage = "This swing could not be saved. \(error.localizedDescription)"
                        if challengeTurn != nil { throw BenchmarkFailure("Couldn’t save this challenge swing. Try another take.") }
                    }
                }
                completion = result
                if automaticRuns <= 1 {
                    busy = false
                    finishedSwing = id
                    playbackPage = .replay
                    if challengeTurn != nil { showMatch() }
                }
                status = "Swing ready"
            } catch is CancellationError where mode == "camera" {
                if SwingLibrary.cameraMovieURL(id: id) != nil {
                    cloudBackup.failed(id, stage: "reconstruction", reason: "Capture cancelled")
                }
                cameraCue = nil; captureVisible = false; capture.stop()
                busy = false; status = ""; progress = nil
                preparePreview()
            } catch {
                if mode == "camera", SwingLibrary.cameraMovieURL(id: id) != nil {
                    cloudBackup.failed(id, stage: "reconstruction", reason: error.localizedDescription)
                }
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
        if completion.mode == "live-camera-end-of-input" { payload["cameraBattingSide"] = completion.battingSide }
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
    @State private var showPrivacy = false
    @State private var showSettings = false
    @State private var cameraCutoutOnLeft = false
    @AppStorage("swingCountdownSound") private var countdownSoundEnabled = true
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
        .onAppear {
            updateCutoutSide()
            model.startLaunch()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            updateCutoutSide()
        }
        .onChange(of: phase) { _, phase in model.visibilityChanged(phase == .active) }
    }

    private func updateCutoutSide() {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        switch UIDevice.current.orientation {
        case .landscapeLeft: cameraCutoutOnLeft = true
        case .landscapeRight: cameraCutoutOnLeft = false
        default:
            let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }
            cameraCutoutOnLeft = scene?.effectiveGeometry.interfaceOrientation == .landscapeRight
        }
    }

    @ViewBuilder private func playback(_ swing: BenchmarkCompletion) -> some View {
        if model.playbackPage == .matching {
            if let entry = model.reel {
                if let challenge = model.scoredChallenge {
                    let standing = model.standings.board(referenceID: challenge.target.id, versionID: challenge.attempt.versionID)
                        .first { $0.participant.id == challenge.participant.id }
                    FavoriteMetComparison(motion: entry.swing.motion, battingSide: entry.swing.battingSide,
                        target: challenge.target, targetScore: challenge.attempt.cosine, overall: entry.match,
                        username: challenge.participant.name, personalBest: standing?.best.cosine,
                        competition: model.competition, sharedAttempt: challenge.attempt.globalBoardPlayerID != nil ? challenge.attempt : nil,
                        onBack: {
                            model.lastBoardReferenceID = challenge.target.id
                            model.switchInput(model.inputMode == .library ? .library : .leaderboards)
                        }, onRetry: { model.startChallenge(challenge.target) },
                        onFirst3D: { presented, submitted, callback, rig in
                            model.firstPresented(presented, submitted: submitted, callback: callback,
                                                 origin: entry.swing.origin, rig: rig)
                        })
                        .onAppear { model.awaitFirst3DFrame(origin: entry.swing.origin) }
                } else {
                    MatchReelView(motion: entry.swing.motion, battingSide: entry.swing.battingSide,
                                  match: entry.match, username: entry.swing.capturedNickname ?? swingMatchUsername,
                                  onBack: model.returnToSoloReplay, onComplete: model.completeMatch)
                }
            } else {
                VStack(spacing: 16) {
                    if let reason = model.challengeRetakeReason, let target = model.challengeTarget {
                        Text("Take another swing").font(.title2.bold())
                        Text(reason)
                        Button("Try again") { model.startChallenge(target) }
                            .buttonStyle(.borderedProminent)
                        Button("Leaderboard") { model.switchInput(.leaderboards) }
                    } else if let error = model.matchError {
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
            // The phone reserves space at both ends. Use the outer edge for the
            // navigation rail whenever the camera cutout is on the opposite side.
            let railEdge: Edge.Set = cameraCutoutOnLeft ? .trailing : []
            ZStack(alignment: .trailing) {
                (model.inputMode == .leaderboards ? Color(red: 0.045, green: 0.077, blue: 0.12) : Color.black)
                    .ignoresSafeArea()
                Group {
                    if model.inputMode == .leaderboards {
                        if let catalog = model.metCatalog {
                            FavoriteMetBoard(library: catalog, store: model.standings, competition: model.competition,
                                initialReferenceID: model.lastBoardReferenceID,
                                onChallenge: model.startChallenge).padding(.trailing, SwingOperatorRail.gutter)
                        } else if let error = model.catalogError {
                            VStack { Text(error); Button("Retry", action: model.loadMetCatalog) }
                        } else {
                            ProgressView("Opening the Mets roster…")
                        }
                    } else if model.inputMode == .library {
                        SwingLibraryPanel(model: model, backup: model.cloudBackup) { entry in
                            model.openSavedSwing(entry)
                        }
                        .padding(.trailing, SwingOperatorRail.gutter)
                    } else if let result = model.completion {
                        HStack(spacing: 16) {
                            media.frame(maxWidth: .infinity, maxHeight: .infinity)
                            ScrollView { replayActions(result) }
                                .frame(width: min(252, geometry.size.width * 0.34))
                        }
                        .padding(12).padding(.trailing, SwingOperatorRail.gutter)
                    } else if let swing = model.processingSwing {
                        SwingProcessingView(swing: swing)
                    } else {
                        cameraStage
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea(.container, edges: model.inputMode == .camera && model.completion == nil ? [] : railEdge)
                .accessibilityHidden(showSettings)
                if !model.busy && !showSettings {
                    SwingOperatorRail(selected: model.inputMode, select: { destination in
                        if destination != model.inputMode || model.completion != nil { model.switchInput(destination) }
                    }, hasLeaderboards: model.matchingAvailable)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                    .ignoresSafeArea(.container, edges: railEdge)
                    if model.inputMode == .library || (model.inputMode == .camera && model.completion != nil) {
                        VStack {
                            Spacer()
                            SwingSettingsButton { showSettings = true }
                        }
                        .padding(.trailing, 12).padding(.bottom, 12)
                    }
                }
                if showSettings {
                    SwingCaptureSettingsPanel(model: model, swingMatchEnabled: $swingMatchEnabled,
                                              onDone: { showSettings = false }) {
                        benchmarkMenu
                    }
                }
            }
        }
            .preferredColorScheme(.dark)
            .tint(Color(red: 0.31, green: 0.60, blue: 1))
            .sheet(isPresented: $showPrivacy) {
                NavigationStack {
                    List {
                        Section("On this iPhone") {
                            Text("This iPhone tracks and matches your swing. Library saves the replay. Local player profiles and timing reports are stored on this device.")
                        }
                        if model.competition.isConfigured {
                            Section("Competition") {
                                Text("Try to Match shares your nickname and best score on that Met’s leaderboard. Other players can see your rank. Ordinary captures stay off the leaderboard.")
                            }
                        }
                        if model.cloudBackup.bucket != nil {
                            Section("Mets staff backup") {
                                Text("Each recording syncs to private Mets storage when this iPhone is online. A successful solve also syncs its tracking data, 3D swing and match results for analysis. For deletion requests, contact bhansen@nymets.com with the recording date or clip reference.")
                            }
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

    private var cameraStage: some View {
        ZStack(alignment: .bottom) {
            media.frame(maxWidth: .infinity, maxHeight: .infinity)
            if model.cameraCue == nil {
                if model.busy {
                    processingStatus
                } else {
                    VStack(alignment: .trailing, spacing: 6) {
                        if !model.status.isEmpty {
                            Text(model.status).font(.caption).padding(6)
                                .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 6))
                        }
                        HStack(spacing: 12) {
                            SwingSettingsButton { showSettings = true }
                            Button { model.run("camera", countdownSound: countdownSoundEnabled) } label: {
                                HStack(spacing: 10) {
                                    ZStack {
                                        Circle().strokeBorder(.white, lineWidth: 1.5).frame(width: 24, height: 24)
                                        Circle().fill(.red).frame(width: 15, height: 15)
                                    }
                                    Text("Start countdown").font(.subheadline.bold())
                                }
                                .padding(.horizontal, 17).frame(minHeight: 52)
                                .background(.black.opacity(0.82), in: Capsule())
                                .overlay { Capsule().strokeBorder(.white.opacity(0.42), lineWidth: 1) }
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("startCameraCountdown")
                            .disabled(model.preparingPreview || model.cameraPermission == .denied || model.cameraPermission == .restricted)
                        }
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.leading, 72).padding(.trailing, 12)
                    .padding(.bottom, 12)
                }
            }
        }
        .overlay(alignment: .topLeading) {
            if !model.busy && model.cameraCue == nil {
                VStack(alignment: .leading, spacing: 6) {
                    challengeBanner
                    HStack(spacing: 6) {
                        if model.challengeTarget == nil {
                            ChallengeParticipantPicker(store: model.standings, onSelection: model.applyCameraProfile)
                                .background(.black.opacity(0.82), in: Capsule())
                        }
                        if let hand = model.standings.currentParticipant?.handedness, hand != .switchHitter {
                            Text(model.cameraSide == "L" ? "LHH" : "RHH").font(.caption.bold())
                                .padding(.horizontal, 11).frame(minHeight: 40)
                                .background(.black.opacity(0.82), in: Capsule())
                                .accessibilityIdentifier("captureProfileSide")
                        } else {
                            CameraHitterSideControl(side: model.cameraSide, select: model.setHitterSide)
                        }
                    }
                }
                    .padding(.leading, 12)
                    .padding(.top, 54)
            }
        }
    }


    @ViewBuilder private var challengeBanner: some View {
        if let target = model.challengeTarget {
            HStack(spacing: 12) {
                Label("\(target.name) · \(target.side)", systemImage: "trophy.fill")
                    .font(.subheadline.bold())
                ChallengeParticipantPicker(store: model.standings, onSelection: model.applyCameraProfile, promptForFirstPlayer: true)
                Button {
                    model.endChallenge()
                } label: {
                    Image(systemName: "xmark.circle.fill").frame(minWidth: 32, minHeight: 32)
                }.buttonStyle(.plain).accessibilityLabel("End player challenge")
            }
            .padding(.horizontal, 10).background(.black.opacity(0.86), in: Capsule())
        }
    }

    private var processingStatus: some View {
        HStack(spacing: 10) {
            if let progress = model.progress {
                ProgressView(value: progress).frame(width: 72)
            } else {
                ProgressView().controlSize(.small)
            }
            Text(model.status).font(.subheadline.monospacedDigit())
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .foregroundStyle(.white)
        .background(.black.opacity(0.80), in: Capsule())
        .frame(maxWidth: .infinity)
        .padding(.bottom, 8)
    }


    private var benchmarkMenu: some View {
        Menu {
            Button("Privacy", systemImage: "hand.raised") { showSettings = false; showPrivacy = true }
            if model.matchingAvailable {
                Button("Edit username", systemImage: "person.circle") {
                    showSettings = false
                    usernameDraft = swingMatchUsername
                    editingUsername = true
                }
            }
            if SavedReelSwing.isAvailable {
                Button("Open last swing", systemImage: "arrow.counterclockwise") { showSettings = false; model.openSavedSwing() }
            }
            if model.diagnosticsAvailable { Button("Run bundled benchmark video") { showSettings = false; model.run("video") } }
            if model.fixturesAvailable {
                Menu("2D reconstruction fixtures") {
                    Button("Run fixture 1") { showSettings = false; model.run("fixture-1") }
                    Button("Run fixture 2") { showSettings = false; model.run("fixture-2") }
                }
            }
        } label: { Image(systemName: "ellipsis.circle").font(.title3) }
        .accessibilityLabel("Benchmark diagnostics")
    }

    @ViewBuilder private var media: some View {
        if model.captureVisible {
            Group {
                if model.simulatorCameraSample != nil, let player = model.preview {
                    VideoPlayer(player: player).allowsHitTesting(false)
                        .overlay(alignment: .bottomLeading) {
                            Text("Simulated capture").font(.caption).padding(6).background(.black.opacity(0.75))
                                .padding(.leading, 65).padding(.bottom, 18)
                        }
                } else {
                    BenchmarkPreview(session: model.capture.session)
                }
            }
                .overlay {
                    if !model.busy || model.cameraCue != nil {
                        CameraCaptureOverlay(cue: model.cameraCue, frames: model.frameCount,
                            soundEnabled: countdownSoundEnabled,
                            toggleSound: { countdownSoundEnabled.toggle() },
                            cancel: model.cancelCameraCountdown)
                    }
                }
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
        }
    }

    private func replayActions(_ result: BenchmarkCompletion) -> some View {
        VStack(alignment: .leading, spacing: 12) {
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
            if model.finishedSwing != nil {
                Button("Watch swing replay", systemImage: "play.rectangle.fill") {
                    model.playbackPage = .replay
                }.accessibilityIdentifier("watchSwingReplay")
            }
            Button(model.inputMode == .camera ? "Record another swing" : "Use phone camera", systemImage: "camera") { model.switchInput(.camera) }
                .disabled(model.busy)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func replayTitle(_ result: BenchmarkCompletion) -> String {
        if let sample = model.samples.first(where: { $0.file == result.source }) {
            return "\(sample.title) · \(sample.handedness)"
        }
        return result.mode == "live-camera-end-of-input" ? "Live camera" : result.source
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
        private var coordinator: AVCaptureDevice.RotationCoordinator?
        private var rotationObservation: NSKeyValueObservation?
        var layerSession: AVCaptureSession? {
            get { (layer as? AVCaptureVideoPreviewLayer)?.session }
            set {
                let preview = layer as! AVCaptureVideoPreviewLayer
                preview.session = newValue; preview.videoGravity = .resizeAspect
                rotationObservation = nil
                coordinator = nil
                if let device = newValue?.inputs.compactMap({ ($0 as? AVCaptureDeviceInput)?.device }).first {
                    let rotation = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: preview)
                    coordinator = rotation
                    rotationObservation = rotation.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak preview] rotation, _ in
                        let angle = rotation.videoRotationAngleForHorizonLevelPreview
                        if let connection = preview?.connection, connection.isVideoRotationAngleSupported(angle) {
                            connection.videoRotationAngle = angle
                        }
                    }
                }
            }
        }
    }
}
