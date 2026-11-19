import SwiftUI
import AVFoundation

@MainActor
final class ReplayModel: ObservableObject {
    let player: AVPlayer
    let result: PoseResult
    @Published var time = 0.0
    @Published var playing = false
    @Published var speed: Float = 0.25
    @Published private(set) var actualRate: Float = 0
    @Published var overlay = true
    private var observer: Any?
    private var endObserver: NSObjectProtocol?
    private var readinessObserver: NSKeyValueObservation?
    private var rateObserver: NSKeyValueObservation?
    private var active = false
    private var autoplayPending = true
    private var seekGeneration = 0
    init(url: URL, result: PoseResult) {
        self.result = result
        player = AVPlayer(url: url)
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 60), queue: .main) { [weak self] time in
            Task { @MainActor in self?.time = max(0, time.seconds) }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: player.currentItem, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.playing = false }
        }
        readinessObserver = player.currentItem?.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in self?.autoplayIfReady() }
        }
        rateObserver = player.observe(\.rate, options: [.initial, .new]) { [weak self] player, _ in
            let rate = player.rate
            Task { @MainActor in self?.actualRate = rate }
        }
    }
    deinit {
        if let observer { player.removeTimeObserver(observer) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
    }
    func toggle() {
        autoplayPending = false
        if playing { pause() }
        else if time >= result.duration - 0.03 {
            seekGeneration += 1
            let generation = seekGeneration
            player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                Task { @MainActor in guard let self, finished, self.active, self.seekGeneration == generation else { return }; self.playing = true; self.player.playImmediately(atRate: self.speed) }
            }
        } else { playing = true; player.playImmediately(atRate: speed) }
    }
    func activate() { active = true; autoplayIfReady() }
    func deactivate() { active = false; pause() }
    private func autoplayIfReady() {
        guard active, autoplayPending, player.currentItem?.status == .readyToPlay else { return }
        autoplayPending = false
        playing = true
        player.playImmediately(atRate: speed)
    }
    func pause() { seekGeneration += 1; autoplayPending = false; playing = false; player.pause() }
    func changeSpeed(_ rate: Float) {
        autoplayPending = false
        if playing { player.rate = rate }
    }
    func seek(_ value: Double) {
        pause()
        time = value
        player.seek(to: CMTime(seconds: value, preferredTimescale: 60000), toleranceBefore: .zero, toleranceAfter: .zero)
    }
    var trackingStatus: String {
        guard let frame = result.frame(at: time) else { return "No pose at this time" }
        if frame.people > 1 { return "Multiple people · skeleton hidden" }
        let count = frame.points.values.filter(\.visible).count
        return count >= 5 ? "\(count) joints visible · estimated 2D pose" : "No reliable pose · keep your full body in view"
    }
}

final class ReplaySurface: UIView {
    let video = AVPlayerLayer()
    private let bones = CAShapeLayer()
    private let joints = CAShapeLayer()
    private let uncertain = CAShapeLayer()
    weak var player: AVPlayer?
    var result: PoseResult?
    var showOverlay = true
    private var displayLink: CADisplayLink?
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        video.videoGravity = .resizeAspect
        layer.addSublayer(video)
        for shape in [bones, joints, uncertain] { layer.addSublayer(shape) }
        bones.strokeColor = UIColor.systemMint.cgColor; bones.fillColor = UIColor.clear.cgColor; bones.lineWidth = 3
        joints.fillColor = UIColor.systemMint.cgColor
        uncertain.fillColor = UIColor.systemOrange.cgColor
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        displayLink?.invalidate(); displayLink = nil
        if window != nil {
            let link = CADisplayLink(target: self, selector: #selector(renderPose))
            link.add(to: .main, forMode: .common); displayLink = link
        }
    }
    override func layoutSubviews() { super.layoutSubviews(); video.frame = bounds; renderPose() }
    @objc func renderPose() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        // AVPlayerLayer owns the actual aspect-fit rect, including orientation and letterboxing.
        let rect = video.videoRect
        guard showOverlay, video.isReadyForDisplay, rect.width > 0,
              let time = player?.currentTime().seconds, let frame = result?.frame(at: time) else {
            bones.path = nil; joints.path = nil; uncertain.path = nil; return
        }
        let lines = UIBezierPath(), dots = UIBezierPath(), low = UIBezierPath()
        for (p, q) in Skeleton.visibleBones(in: frame) {
            lines.move(to: Skeleton.map(p, into: rect)); lines.addLine(to: Skeleton.map(q, into: rect))
        }
        for p in frame.points.values where p.visible {
            let center = Skeleton.map(p, into: rect)
            let circle = UIBezierPath(ovalIn: CGRect(x: center.x - 4, y: center.y - 4, width: 8, height: 8))
            (p.confidence < 0.6 ? low : dots).append(circle)
        }
        bones.path = lines.cgPath; joints.path = dots.cgPath; uncertain.path = low.cgPath
    }
    func detach() { displayLink?.invalidate(); displayLink = nil; video.player = nil }
}

struct PlayerSurface: UIViewRepresentable {
    @ObservedObject var replay: ReplayModel
    func makeUIView(context: Context) -> ReplaySurface {
        let view = ReplaySurface(); view.video.player = replay.player; view.player = replay.player; view.result = replay.result
        return view
    }
    func updateUIView(_ view: ReplaySurface, context: Context) { view.showOverlay = replay.overlay; view.renderPose() }
    static func dismantleUIView(_ view: ReplaySurface, coordinator: ()) { view.detach() }
}

struct ReplayView: View {
    @StateObject private var replay: ReplayModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var settings = false
    let warning: String
    let retry: () -> Void
    init(url: URL, result: PoseResult, warning: String, retry: @escaping () -> Void) {
        _replay = StateObject(wrappedValue: ReplayModel(url: url, result: result))
        self.warning = warning; self.retry = retry
    }
    var body: some View {
        ZStack {
            PlayerSurface(replay: replay).ignoresSafeArea().accessibilityIdentifier("replayVideo")
                .accessibilityValue("Upright video \(Int(replay.result.displayWidth)) × \(Int(replay.result.displayHeight))")
            VStack {
                HStack {
                    Spacer()
                    Button { replay.pause(); settings = true } label: { Image(systemName: "gearshape").font(.title3).padding(12) }
                        .background(.black.opacity(0.5), in: Circle()).accessibilityLabel("Replay settings").accessibilityIdentifier("settingsButton")
                }
                Spacer()
                HStack(spacing: 14) {
                    Button { replay.toggle() } label: { Image(systemName: replay.playing ? "pause.fill" : "play.fill").frame(width: 30, height: 34) }
                        .accessibilityLabel(replay.playing ? "Pause" : "Play").accessibilityIdentifier("playPause")
                        .accessibilityValue(String(format: "Actual playback rate %.2f", replay.actualRate))
                    Text(replay.speed == 0.25 ? "¼×" : replay.speed == 0.5 ? "½×" : "1×").font(.caption.weight(.semibold))
                    Slider(value: Binding(get: { replay.time }, set: { replay.seek($0) }), in: 0...max(0.01, replay.result.duration))
                        .tint(.white).accessibilityLabel("Video position").accessibilityIdentifier("scrubber")
                    Button { replay.pause(); retry() } label: { Image(systemName: "arrow.counterclockwise").font(.title3).frame(width: 34, height: 34) }
                        .accessibilityLabel("Try another swing").accessibilityIdentifier("tryAgain")
                }.padding(.horizontal, 14).padding(.vertical, 6).background(.black.opacity(0.55), in: Capsule())
            }.padding(16)
        }.foregroundStyle(.white)
            .onAppear {
                if scenePhase == .active { replay.activate(); UIApplication.shared.isIdleTimerDisabled = true }
            }
            .onDisappear { replay.deactivate(); UIApplication.shared.isIdleTimerDisabled = false }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { replay.activate() } else { replay.deactivate() }
                UIApplication.shared.isIdleTimerDisabled = phase == .active
            }
            .sheet(isPresented: $settings) { replaySettings }
    }
    private var replaySettings: some View {
        NavigationStack {
            Form {
                Section("Playback") {
                    Picker("Speed", selection: $replay.speed) {
                        Text("¼×").tag(Float(0.25)); Text("½×").tag(Float(0.5)); Text("1×").tag(Float(1))
                    }.pickerStyle(.segmented).onChange(of: replay.speed) { _, speed in replay.changeSpeed(speed) }
                    Toggle("Show skeleton", isOn: $replay.overlay).tint(.mint).accessibilityIdentifier("overlayToggle")
                }
                Section("This clip") {
                    Text(replay.result.summary).font(.subheadline.monospacedDigit()).accessibilityIdentifier("clipMetadata")
                    Text(String(format: "Processed in %.2f s · all %d frames analyzed", replay.result.processingSeconds, replay.result.frames.count))
                        .accessibilityIdentifier("processingTime")
                    if !warning.isEmpty { Text(warning).foregroundStyle(.orange) }
                }
                Section("Pose tracking") {
                    Text(replay.trackingStatus).accessibilityIdentifier("trackingStatus")
                    Text("Mint joints: higher confidence. Orange: uncertain. Missing or very uncertain joints are hidden. Multiple people hide the skeleton for that frame.")
                    Text("Estimated 2D body pose, processed on this iPhone. No bat tracking or validated biomechanics metrics.")
                }
            }.navigationTitle("Replay settings").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { settings = false }.accessibilityIdentifier("settingsDone") } }
        }.presentationDetents([.medium, .large])
    }
}
