import AVFoundation
import QuartzCore
import SwiftUI

private enum IntroStage { case video, motion }

/// The movie is the clock for the reconstructed pose. A motion-only replay uses
/// the monotonic clock, including the same pause and background behavior.
@MainActor
private final class IntroPlayback: ObservableObject {
    let replay: SwingVideoReplay?
    let player: AVPlayer?
    let motionDuration: Double
    @Published private(set) var stage: IntroStage
    @Published private(set) var pass = 0
    @Published private(set) var userPaused = false
    @Published private(set) var ended = false
    @Published private(set) var videoAvailable: Bool
    @Published private(set) var sceneReady = false
    private var active = false
    private var prepared = false
    private var running = false
    private var left = false
    private var movieEnded = false
    private var heldAt = 0.0
    private var resumedAt = 0.0

    init(swing: BenchmarkCompletion, startAt3D: Bool) {
        replay = swing.videoReplay
        motionDuration = swing.motion.time_seconds.last ?? 0
        videoAvailable = swing.videoReplay != nil
        stage = swing.videoReplay != nil && !startAt3D ? .video : .motion
        player = swing.videoReplay.map {
            let item = AVPlayerItem(url: $0.url)
            item.forwardPlaybackEndTime = CMTime(seconds: $0.lastPTS, preferredTimescale: 60000)
            let player = AVPlayer(playerItem: item)
            player.isMuted = true
            player.actionAtItemEnd = .pause
            return player
        }
    }

    var rate: Float { stage == .video ? 0.5 : 0.25 }
    private var duration: Double { videoAvailable ? replay?.duration ?? motionDuration : motionDuration }

    var position: Double {
        if prepared, videoAvailable, let replay, let player {
            let seconds = player.currentTime().seconds
            if seconds.isFinite { return min(duration, max(0, seconds - replay.firstPTS)) }
        }
        let elapsed = running ? (CACurrentMediaTime() - resumedAt) * Double(rate) : 0
        return min(duration, max(0, heldAt + elapsed))
    }

    func scenePresented() {
        sceneReady = true
        updateRunning()
    }

    func setActive(_ value: Bool) {
        active = value
        updateRunning()
    }

    func togglePlay() {
        if ended { restart(); return }
        userPaused.toggle()
        updateRunning()
    }

    func showMotion() {
        guard !left, stage == .video else { return }
        stopRunning()
        sceneReady = false
        stage = .motion
        restart()
    }

    private func restart() {
        stopRunning()
        prepared = false
        heldAt = 0
        movieEnded = false
        ended = false
        userPaused = false
        pass += 1
    }

    func leave() {
        left = true
        stopRunning()
    }

    private func stopRunning() {
        if running { heldAt = position }
        running = false
        player?.pause()
    }

    private func updateRunning() {
        let shouldRun = active && prepared && !left && !userPaused && !ended && (stage == .video || sceneReady)
        guard shouldRun != running else { return }
        if shouldRun {
            resumedAt = CACurrentMediaTime()
            running = true
            if videoAvailable { player?.playImmediately(atRate: rate) }
        } else { stopRunning() }
    }

    func runPass(automatch: Bool, onFinish: () -> Void) async {
        let generation = pass
        var endObserver: NSObjectProtocol?
        defer {
            if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        }
        if videoAvailable, let replay, let player, let item = player.currentItem {
            endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                object: item, queue: .main) { [weak self] _ in
                    Task { @MainActor in
                        guard self?.pass == generation, self?.prepared == true else { return }
                        self?.movieEnded = true
                    }
                }
            let start = CMTime(seconds: replay.firstPTS, preferredTimescale: 60000)
            let sought = await player.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero)
            guard !Task.isCancelled, generation == pass, !left else { return }
            if !sought || item.status == .failed { videoAvailable = false }
        }
        if !videoAvailable && stage == .video { showMotion(); return }
        prepared = true
        updateRunning()

        while !Task.isCancelled && pass == generation && !left {
            if videoAvailable, player?.currentItem?.status == .failed {
                stopRunning()
                videoAvailable = false
                if stage == .video { showMotion(); return }
                updateRunning()
            }
            if running && (movieEnded || position >= duration - 0.0001) {
                stopRunning()
                ended = true
                if stage == .video { showMotion() }
                else if automatch { leave(); onFinish() }
                return
            }
            do { try await Task.sleep(for: .milliseconds(35)) } catch { return }
        }
    }
}

struct SwingReplayIntro: View {
    let swing: BenchmarkCompletion
    let rig: ReplayRig
    let matchingEnabled: Bool
    let startAt3D: Bool
    let onSceneReadyToRender: () -> Void
    let onFirst3D: (Double, Double, Double, ReplayRig) -> Void
    let onFinish: () -> Void
    let onClose: () -> Void
    @StateObject private var clock: IntroPlayback
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(swing: BenchmarkCompletion, rig: ReplayRig, matchingEnabled: Bool, startAt3D: Bool = false,
         onSceneReadyToRender: @escaping () -> Void, onFirst3D: @escaping (Double, Double, Double, ReplayRig) -> Void,
         onFinish: @escaping () -> Void, onClose: @escaping () -> Void) {
        self.swing = swing
        self.rig = rig
        self.matchingEnabled = matchingEnabled
        self.startAt3D = startAt3D
        self.onSceneReadyToRender = onSceneReadyToRender
        self.onFirst3D = onFirst3D
        self.onFinish = onFinish
        self.onClose = onClose
        _clock = StateObject(wrappedValue: IntroPlayback(swing: swing, startAt3D: startAt3D))
    }

    var body: some View {
        ZStack {
            media.ignoresSafeArea()
            controls.padding(.horizontal, 14).padding(.vertical, 8)
        }
        .background(.black)
        .preferredColorScheme(.dark)
        .statusBarHidden(true)
        .onAppear { clock.setActive(scenePhase == .active) }
        .onDisappear { clock.setActive(false) }
        .onChange(of: scenePhase) { _, next in clock.setActive(next == .active) }
        .task(id: clock.pass) { await clock.runPass(automatch: matchingEnabled && !startAt3D, onFinish: onFinish) }
    }

    private var media: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let pip = clock.stage == .motion
            ZStack {
                Color.black
                if pip {
                    BenchmarkScene(motion: swing.motion,
                        time: Binding(get: { clock.position }, set: { _ in }),
                        playing: .constant(false), rig: rig, battingSide: swing.battingSide,
                        onPresented: { presented, submitted, callback, usedRig in
                            onFirst3D(presented, submitted, callback, usedRig)
                            clock.scenePresented()
                        })
                        .onAppear(perform: onSceneReadyToRender)
                }
                if clock.videoAvailable, let replay = clock.replay, let player = clock.player {
                    let ratio = max(0.01, replay.aspectRatio)
                    let pipWidth = min(size.width * 0.26, size.height * 0.36 * ratio)
                    let width = pip ? pipWidth : size.width
                    let height = pip ? width / ratio : size.height
                    let sideInset = max(geometry.safeAreaInsets.trailing, 44) + 14
                    let topInset = max(geometry.safeAreaInsets.top, 8) + 44
                    SwingVideoOverlay(player: player, replay: replay, showOverlay: true)
                        .frame(width: width, height: height)
                        .clipShape(RoundedRectangle(cornerRadius: pip ? 10 : 0))
                        .overlay { if pip { RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.65), lineWidth: 1) } }
                        .shadow(color: .black.opacity(pip ? 0.45 : 0), radius: 8)
                        .position(x: pip ? size.width - sideInset - width/2 : size.width/2,
                                  y: pip ? topInset + height/2 : size.height/2)
                        .allowsHitTesting(false)
                        .accessibilityLabel(pip ? "Source video inset" : "Source video with 2D body and bat tracking")
                        .accessibilityIdentifier(pip ? "introVideoPiP" : "introOverlayVideo")
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: pip)
                }
            }
        }
    }

    private var controls: some View {
        let video = clock.stage == .video
        return VStack {
            HStack {
                Button { clock.leave(); onClose() } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Close replay").accessibilityIdentifier("introClose")
                .background(.black.opacity(0.72), in: Circle())
                Text(video ? "2D replay" : "Your 3D swing")
                    .font(.headline)
                    .padding(.horizontal, 13).frame(height: 34)
                    .background(.black.opacity(0.72), in: Capsule())
                    .accessibilityIdentifier(video ? "introVideoStage" : "intro3DStage")
                Spacer()
            }
            Spacer()
            HStack {
                Button { clock.togglePlay() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: clock.ended ? "arrow.counterclockwise" : clock.userPaused ? "play.fill" : "pause.fill")
                        Text(video ? "½×" : "¼×").monospacedDigit()
                    }
                    .padding(.horizontal, 14).frame(minHeight: 44)
                    .background(.black.opacity(0.72), in: Capsule())
                }
                .accessibilityLabel(clock.ended ? "Replay swing" : clock.userPaused ? "Play swing" : "Pause swing")
                .accessibilityIdentifier("introPause")
                Spacer()
                if video || matchingEnabled {
                    Button {
                        if video { clock.showMotion() }
                        else { clock.leave(); onFinish() }
                    } label: {
                        HStack(spacing: 8) {
                            Text(video ? "3D replay" : "Swing Match")
                            Image(systemName: "chevron.right")
                        }
                        .padding(.horizontal, 15).frame(minHeight: 44)
                        .background(.black.opacity(0.72), in: Capsule())
                    }
                    .disabled(!video && !clock.sceneReady)
                    .accessibilityIdentifier("introNext")
                }
            }
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.white)
        .buttonStyle(.plain)
    }
}
