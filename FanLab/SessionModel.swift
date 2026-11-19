import SwiftUI
import AVFoundation
import AudioToolbox

@MainActor
final class CountdownVoice: NSObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var pending: CheckedContinuation<Void, Never>?
    private var pendingUtterance: AVSpeechUtterance?
    override init() { super.init(); synthesizer.delegate = self }
    func say(_ word: String) async {
        await withCheckedContinuation { continuation in
            pending = continuation
            let utterance = AVSpeechUtterance(string: word)
            pendingUtterance = utterance
            utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
            utterance.rate = 0.48
            synthesizer.speak(utterance)
        }
    }
    func cancel() { synthesizer.stopSpeaking(at: .immediate); finish() }
    private func finish() { let continuation = pending; pending = nil; pendingUtterance = nil; continuation?.resume() }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in if self.pendingUtterance === utterance { self.finish() } }
    }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in if self.pendingUtterance === utterance { self.finish() } }
    }
}

@MainActor
final class SessionModel: ObservableObject {
    enum Phase: Equatable { case loading, ready, counting(Int), starting, recording, processing, replay, failed }
    @Published var phase: Phase = .loading
    @Published var cameraDevice: AVCaptureDevice?
    @Published var exposureReading: ExposureReading?
    @Published var moreLightNeeded = false
    @Published var mode = "Choosing the best camera format…"
    @Published var message = ""
    @Published var progress = 0.0
    @Published var processingStarted = Date()
    @Published var result: PoseResult?
    @Published var clip: URL?
    @Published var motion: ReconstructedMotion?
    @Published var battingSide: BattingSide? {
        didSet { if !fixture { UserDefaults.standard.set(battingSide?.rawValue, forKey: "battingSide") } }
    }
    private struct ProcessedSwing { let pose: PoseResult; let motion: ReconstructedMotion?; let warning: String }
    private var reconstructionStarted: ContinuousClock.Instant?
    let camera = CameraController()
    var orientationProvider: (() -> CameraOrientationSnapshot?)?
    private let voice = CountdownVoice()
    private var work: Task<Void, Never>?
    private var processing: Task<ProcessedSwing, Error>?
    private var generation = UUID()
    private let preprocessedFixture = ProcessInfo.processInfo.arguments.contains("--fixture-preprocessed")
    private let recordedFixture = ProcessInfo.processInfo.arguments.contains("--fixture-recorded-video")
    private let fixture = ProcessInfo.processInfo.arguments.contains("--ui-testing")

    init() {
        battingSide = fixture ? nil : UserDefaults.standard.string(forKey: "battingSide").flatMap(BattingSide.init(rawValue:))
        camera.onExposureUpdate = { [weak self] reading, lowLight in
            self?.exposureReading = reading; self?.moreLightNeeded = lowLight
        }
        camera.onInterruption = { [weak self] message in
            guard let self, !self.fixture, self.phase != .replay, self.phase != .processing else { return }
            self.cancel(message: message)
        }
    }
    func prepare() {
        work?.cancel()
        let token = UUID(); generation = token
        phase = .loading; exposureReading = nil; moreLightNeeded = false
        Task.detached(priority: .utility) { try? await BodyBatMotionEngine.shared.prewarm() }
        if !fixture || recordedFixture { Task.detached(priority: .utility) { _ = try? await BatModelStore.shared.makeDetector() } }
        work = Task {
            do {
                if fixture { mode = "Test fixture · camera simulation" }
                else { mode = try await camera.prepare(); cameraDevice = camera.device }
                guard !Task.isCancelled, generation == token else { return }
                phase = .ready
                UIApplication.shared.isIdleTimerDisabled = true
            } catch { if generation == token { fail(error) } }
        }
    }

    func start() {
        guard phase == .ready, let side = battingSide else { return }
        let token = UUID(); generation = token
        UIApplication.shared.isIdleTimerDisabled = true
        phase = .starting
        work = Task {
            do {
                if !fixture { _ = try await camera.lockSportsExposure() }
                try Task.checkCancellation()
                guard generation == token else { return }
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
                try AVAudioSession.sharedInstance().setActive(true)
                for (index, word) in CapturePolicy.countdown.enumerated() {
                    try Task.checkCancellation()
                    phase = .counting(index + 1)
                    let start = ContinuousClock.now
                    if !fixture { await voice.say(word) }
                    // Every numeral is visible for at least one second and speech fully ends before capture.
                    let elapsed = start.duration(to: .now)
                    if elapsed < .seconds(1) { try await Task.sleep(for: .seconds(1) - elapsed) }
                }
                try Task.checkCancellation()
                guard generation == token else { return }
                phase = .starting
                guard let captureOrientation = orientationProvider?() else {
                    throw NSError(domain: "FanLab.Orientation", code: 1, userInfo: [NSLocalizedDescriptionKey: "Wait for the screen to finish rotating, then try again."])
                }
                let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Swings", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let url = directory.appendingPathComponent("Swing-\(UUID().uuidString).mov")
                let source = url.deletingPathExtension().appendingPathExtension("source.mov")
                var capturedExposure: CaptureExposure?
                if fixture {
                    phase = .recording
                    try await Task.sleep(for: .seconds(CapturePolicy.duration))
                    let size = CGSize(width: 960, height: 540)
                    let transform = FixtureMovie.transform(degrees: captureOrientation.rotationDegrees, size: size)
                    if recordedFixture {
                        let recorded = directory.deletingLastPathComponent().appendingPathComponent("ReplayFixture.mov")
                        try FileManager.default.copyItem(at: recorded, to: source)
                    } else {
                        try await FixtureMovie.write(to: source, size: size, transform: transform, duration: CapturePolicy.cameraLimit)
                    }
                } else {
                    let recorded = try await camera.record(to: source, orientation: captureOrientation) { [weak self] in
                        guard let self, self.generation == token else { return }
                        self.phase = .recording
                        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                        AudioServicesPlaySystemSound(1113)
                    }
                    capturedExposure = recorded.exposure
                    if let exposure = recorded.exposure {
                        try JSONEncoder().encode(exposure).write(to: url.deletingPathExtension().appendingPathExtension("capture.json"), options: .atomic)
                    }
                }
                try Task.checkCancellation()
                guard generation == token else { return }
                camera.stop()
                phase = .processing; progress = 0; clip = url; processingStarted = Date()
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                let captureMode = mode
                let isFixture = fixture && !recordedFixture
                let isRecordedFixture = recordedFixture
                let usesPreprocessed = fixture && recordedFixture && preprocessedFixture
                let processingStart = ContinuousClock.now
                reconstructionStarted = processingStart
                let exposure = capturedExposure
                let job = Task.detached(priority: .userInitiated) {
                    try await ClipFinalizer.selectTwoSeconds(from: source, to: url)
                    if usesPreprocessed {
                        // Explicit simulator fixture only: these files are generated
                        // by the same Swift pipeline on a host with Vision weights.
                        let documents = url.deletingLastPathComponent().deletingLastPathComponent()
                        let poseData = try Data(contentsOf: documents.appendingPathComponent("ReplayFixture.json"))
                        let motionData = try Data(contentsOf: documents.appendingPathComponent("ReplayFixture.motion.json"))
                        let savedPose = try JSONDecoder().decode(PoseResult.self, from: poseData)
                        let savedMotion = try JSONDecoder().decode(ReconstructedMotion.self, from: motionData)
                        try poseData.write(to: url.deletingPathExtension().appendingPathExtension("json"), options: .atomic)
                        try motionData.write(to: url.deletingPathExtension().appendingPathExtension("motion.json"), options: .atomic)
                        return ProcessedSwing(pose: savedPose, motion: savedMotion, warning: "")
                    }
                    var analyzed: PoseResult
                    if isFixture {
                        var example = try MotionInput.example()
                        example.side = side
                        let origin = example.timestamps.first ?? 0
                        example.timestamps = example.timestamps.map { $0 - origin }
                        analyzed = example.fixturePose()
                    } else {
                        let detector = try? await BatModelStore.shared.makeDetector()
                        analyzed = try await PoseProcessor.analyze(url: url, captureMode: isRecordedFixture ? "Recorded validation video" : captureMode, batDetector: detector) { value in
                            Task { @MainActor [weak self] in if self?.generation == token { self?.progress = value } }
                        }
                        if detector == nil { analyzed.batTrackingNote = "Bat model unavailable for this recording." }
                    }
                    analyzed.processingSeconds = HittingMotionEngine.seconds(since: processingStart)
                    analyzed.captureOrientation = captureOrientation
                    analyzed.captureExposure = exposure
                    analyzed.battingSide = side
                    try JSONEncoder().encode(analyzed).write(to: url.deletingPathExtension().appendingPathExtension("json"), options: .atomic)
                    do {
                        let sequence = try MotionInput.bodyBat(pose: analyzed, side: side)
                        var reconstruction = try await BodyBatMotionEngine.shared.predict(sequence)
                        try Task.checkCancellation()
                        reconstruction.totalProcessingSeconds = HittingMotionEngine.seconds(since: processingStart)
                        try JSONEncoder().encode(reconstruction).write(to: url.deletingPathExtension().appendingPathExtension("motion.json"), options: .atomic)
                        return ProcessedSwing(pose: analyzed, motion: reconstruction, warning: "")
                    } catch is CancellationError { throw CancellationError() }
                    catch { return ProcessedSwing(pose: analyzed, motion: nil, warning: "3D unavailable. " + error.localizedDescription) }
                }
                processing = job
                let processed = try await job.value
                try Task.checkCancellation()
                guard generation == token else { return }
                result = processed.pose; motion = processed.motion; message = processed.warning
                phase = .replay
                UIApplication.shared.isIdleTimerDisabled = false
                processing = nil
            } catch {
                if generation == token { fail(error) }
            }
        }
    }
    func cancel(message: String = "Capture stopped. Try again when you’re ready.") {
        generation = UUID(); work?.cancel(); processing?.cancel(); voice.cancel(); camera.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        UIApplication.shared.isIdleTimerDisabled = false
        self.message = message; phase = .failed
    }
    func backgrounded() {
        switch phase {
        case .ready, .loading, .counting, .starting, .recording, .processing: cancel(message: "Capture paused while Fan Lab was away. Try again.")
        default: break
        }
    }
    func motionBecameVisible() {
        guard !preprocessedFixture, var updated = motion, updated.stopToVisibleSeconds == nil, let start = reconstructionStarted, let clip else { return }
        updated.stopToVisibleSeconds = HittingMotionEngine.seconds(since: start)
        motion = updated
        Task.detached(priority: .utility) {
            try? JSONEncoder().encode(updated).write(to: clip.deletingPathExtension().appendingPathExtension("motion.json"), options: .atomic)
        }
    }
    func retry() { result = nil; motion = nil; clip = nil; reconstructionStarted = nil; message = ""; prepare() }
    private func fail(_ error: Error) {
        camera.stop(); voice.cancel()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        UIApplication.shared.isIdleTimerDisabled = false
        message = error.localizedDescription; phase = .failed
    }
}
