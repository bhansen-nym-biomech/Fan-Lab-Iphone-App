import SwiftUI
import AVFoundation
import QuartzCore

@main
struct OpenSideBenchmarkApp: App {
    var body: some Scene { WindowGroup { BenchmarkScreen().preferredColorScheme(.dark) } }
}

@MainActor
final class BenchmarkModel: ObservableObject {
    @Published var status = "Stock candidate • isolated benchmark"
    @Published var completion: BenchmarkCompletion?
    @Published var busy = false
    @Published var captureVisible = false
    @Published var time = 0.0
    @Published var playing = false
    @Published var report = ""
    @Published var frameCount = 120
    let capture = BenchmarkCapture()
    private let pipeline = BenchmarkPipeline()
    private let worker = DispatchQueue(label: "fanlab.benchmark.inference", qos: .userInitiated)
    private var runID = UUID()
    private var reported = false
    private var backgrounded = false
    private var thermalStart = 0
    private var automaticRuns = 1
    private var automaticMode: String?
    private var launchHandled = false
    private var configuration: BenchmarkConfiguration?

    func startLaunch() {
        guard !launchHandled else { return }; launchHandled = true
        UIApplication.shared.isIdleTimerDisabled = true
        do { configuration = try .load() } catch { status = error.localizedDescription; return }
        func argument(_ key: String) -> String? {
            let args = ProcessInfo.processInfo.arguments
            guard let i = args.firstIndex(of: key), i+1 < args.count else { return nil }; return args[i+1]
        }
        if let n = argument("-frames").flatMap(Int.init), [60,120].contains(n) { frameCount = n }
        automaticRuns = min(10, max(1, argument("-runs").flatMap(Int.init) ?? 1))
        if let mode = argument("-benchmark"), ["video", "camera", "fixture-1", "fixture-2"].contains(mode) {
            automaticMode = mode
            Task {
                while UIApplication.shared.applicationState != .active { try? await Task.sleep(for: .milliseconds(100)) }
                self.run(mode)
            }
        }
    }

    func visibilityChanged(_ active: Bool) { if busy && !active { backgrounded = true } }

    private func work<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            worker.async { do { continuation.resume(returning: try body()) } catch { continuation.resume(throwing: error) } }
        }
    }

    func run(_ mode: String) {
        guard !busy else { return }
        busy = true; playing = false; completion = nil; reported = false
        backgrounded = UIApplication.shared.applicationState != .active
        time = 0; report = ""; runID = UUID(); thermalStart = ProcessInfo.processInfo.thermalState.rawValue
        let id = runID, count = frameCount, engine = pipeline
        Task {
            do {
                let config = try configuration ?? .load()
                var captured: CapturedBenchmark?
                var initialLoad = 0.0
                if mode == "camera" {
                    status = "Loading detector models before capture…"
                    initialLoad = try await work { try engine.load() }
                    try await capture.prepare(); captureVisible = true
                    status = "Hold landscape: TOP of phone to your LEFT • one hitter in frame"
                    try await Task.sleep(for: .seconds(2))
                    for n in (1...3).reversed() { status = "\(n)"; try await Task.sleep(for: .seconds(1)) }
                    status = "Swing • recording \(count) frames"
                    captured = try await capture.capture(count: count)
                    captureVisible = false
                }
                status = mode.hasPrefix("fixture") ? "Reconstructing saved 2D fixture…" : "Processing \(count) original video frames…"
                let input = captured
                var result = try await work {
                    if mode.hasPrefix("fixture-") { return try engine.fixture(String(mode.dropFirst(8))) }
                    let url: URL
                    if let input { url = input.url }
                    else {
                        guard let name = config.videoName, let bundled = Bundle.main.url(forResource: name, withExtension: nil) else {
                            throw BenchmarkFailure("Regenerate with --video /path/to/private-swing.mov to test the full pipeline")
                        }
                        url = bundled
                    }
                    return try engine.video(url: url, count: count, side: config.battingSide, capture: input)
                }
                if mode == "camera" { result.metrics["detector_constructor_load_seconds"] = initialLoad }
                guard id == runID else { return }
                completion = result
                status = "Preparing first visible 3D frame…"
                Task {
                    try? await Task.sleep(for: .seconds(15))
                    if self.runID == id && !self.reported {
                        self.finish(presented: nil, submitted: nil, callback: CACurrentMediaTime(), error: "No valid Metal presentation timestamp within 15 seconds")
                    }
                }
            } catch {
                captureVisible = false; capture.stop(); busy = false
                status = "Failed: \(error.localizedDescription)"
                writeFailure(status)
            }
        }
    }

    func firstPresented(_ presented: Double, submitted: Double, callback: Double, origin: Double) {
        guard completion?.origin == origin else { return }
        finish(presented: presented, submitted: submitted, callback: callback, error: nil)
    }

    private func finish(presented: Double?, submitted: Double?, callback: Double, error: String?) {
        guard !reported, let completion else { return }; reported = true
        let foreground = UIApplication.shared.applicationState == .active && !backgrounded
        var metrics = completion.metrics
        if let submitted { metrics["input_to_first_render_submission_seconds"] = submitted-completion.origin }
        let valid = presented.map { $0 >= completion.origin && $0 <= callback } == true && foreground && error == nil
        if valid, let presented { metrics["input_to_first_visible_3d_seconds"] = presented-completion.origin }
        #if targetEnvironment(simulator)
        let platform = "iOS Simulator (not physical iPhone latency)"
        if let submitted { metrics["input_to_gpu_completion_callback_seconds"] = callback-completion.origin; metrics["render_submission_to_gpu_callback_seconds"] = callback-submitted }
        #else
        let platform = "physical iOS device"
        metrics["input_to_presentation_callback_seconds"] = callback-completion.origin
        #endif
        var payload: [String: Any] = [
            "schemaVersion": 1, "runID": runID.uuidString, "createdAt": ISO8601DateFormatter().string(from: Date()),
            "platform": platform, "deviceModel": UIDevice.current.model, "os": UIDevice.current.systemVersion,
            "mode": completion.mode, "source": completion.source, "frameCount": completion.frameCount,
            "warmth": completion.warmth, "outputPoses": completion.motion.time_seconds.count,
            "embeddingValues": completion.motion.embedding.count, "metrics": metrics,
            "visibleMeasurementValid": valid, "foregroundThroughout": foreground,
            "thermalStateAtStart": thermalStart, "thermalStateAtEnd": ProcessInfo.processInfo.thermalState.rawValue,
            "lowPowerMode": ProcessInfo.processInfo.isLowPowerModeEnabled,
            "renderer": "isolated SceneKit joints and bat via Metal; excludes production KinaTrax/video UI",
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
        do {
            let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("OpenSide")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])
            try data.write(to: directory.appendingPathComponent("\(runID).json"), options: .atomic)
            try data.write(to: directory.appendingPathComponent("latest.json"), options: .atomic)
            try JSONEncoder().encode(completion.motion).write(to: directory.appendingPathComponent("latest-motion.json"), options: .atomic)
            print("BENCHMARK_RESULT " + String(decoding: data, as: UTF8.self))
            report = valid ? String(format: "%.3f s to visible 3D • %@", metrics["input_to_first_visible_3d_seconds"]!, platform) : "Presentation timing unavailable/invalid • see report"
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
    var body: some View {
        VStack(spacing: 8) {
            Text("Fan Lab • Open-side benchmark").font(.headline)
            Text(model.status).font(.caption).multilineTextAlignment(.center)
            if model.captureVisible {
                BenchmarkPreview(session: model.capture.session)
            } else if let result = model.completion {
                BenchmarkScene(motion: result.motion, time: $model.time, playing: $model.playing) { presented, submitted, callback in
                    model.firstPresented(presented, submitted: submitted, callback: callback, origin: result.origin)
                }
                    .id(result.origin)
                HStack {
                    Button(model.playing ? "Pause" : "Play ¼×") {
                        if model.time >= (result.motion.time_seconds.last ?? 0) { model.time = 0 }
                        model.playing.toggle()
                    }
                    Slider(value: $model.time, in: 0...max(0.001, result.motion.time_seconds.last ?? 0)) { editing in if editing { model.playing = false } }
                }.disabled(model.busy)
            } else { Spacer(); Text("Private models • stock baseline").foregroundStyle(.secondary); Spacer() }
            Text(model.report).font(.caption.monospacedDigit()).multilineTextAlignment(.center)
            Picker("Frames", selection: $model.frameCount) { Text("60 frames").tag(60); Text("120 frames").tag(120) }.pickerStyle(.segmented)
            HStack { Button("Saved video") { model.run("video") }; Button("Camera") { model.run("camera") } }
            HStack { Button("Fixture 1") { model.run("fixture-1") }; Button("Fixture 2") { model.run("fixture-2") } }
                .font(.caption)
            Text("Fixture tests exclude 2D tracking. Saved video excludes capture. Run twice for a warmed detector baseline.").font(.caption2).foregroundStyle(.secondary)
        }.padding().buttonStyle(.bordered).disabled(model.busy && model.completion == nil && !model.captureVisible)
            .onAppear { model.startLaunch() }
            .onChange(of: phase) { _, phase in model.visibilityChanged(phase == .active) }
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
