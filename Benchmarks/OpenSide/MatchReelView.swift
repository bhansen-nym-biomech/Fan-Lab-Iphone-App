import SwiftUI
import QuartzCore

enum MatchReelPhase: Hashable { case spin, reveal, comparison }

private enum ComparisonLayout: Hashable {
    case splitPreview, overlayPreview, split, overlay
    var isSplit: Bool { self == .splitPreview || self == .split }
    var interactive: Self { isSplit ? .split : .overlay }
    var toggled: Self { isSplit ? .overlay : .split }
}

enum MatchReelTiming {
    static let spinDuration = 6.42
    static let revealDuration = 3.2
}

/// The native scene and the presentation use the same monotonic clock.
private struct ReelClock: Hashable {
    var phase: MatchReelPhase = .spin
    var startTime = CACurrentMediaTime()
    var pausedAt: CFTimeInterval?

    mutating func setPaused(_ paused: Bool, now: CFTimeInterval) {
        if paused {
            if pausedAt == nil { pausedAt = now }
        } else if let pausedAt {
            startTime += now - pausedAt
            self.pausedAt = nil
        }
    }
}

private struct ReelPlaybackTask: Hashable {
    let clock: ReelClock
    let layout: ComparisonLayout
}

struct MatchReelView: View {
    let motion: BenchmarkMotion
    let battingSide: String
    let match: MetsMatchResult
    let username: String
    let onClose: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var clock = ReelClock()
    @State private var ready = false
    @State private var userPaused = false
    @State private var scrubbing = false
    @State private var transportVisible = false
    @State private var overlayTimeline: MatchOverlayTimeline?
    @State private var layout: ComparisonLayout = .splitPreview
    @State private var resetOrbitID = 0
    @State private var round = 0
    @State private var stageError: String?
    @State private var portrait: UIImage?
    @State private var crest: UIImage?

    private let ink = Color(red: 0.044, green: 0.063, blue: 0.091)
    private let paper = Color(red: 0.96, green: 0.97, blue: 0.98)
    private let tag = Color(red: 0.09, green: 0.56, blue: 1)
    private let lightBlue = Color(red: 0.52, green: 0.77, blue: 1)
    private let muted = Color(red: 0.70, green: 0.76, blue: 0.82)

    init(motion: BenchmarkMotion, battingSide: String, match: MetsMatchResult, username: String,
         onClose: @escaping () -> Void) {
        self.motion = motion
        self.battingSide = battingSide
        self.match = match
        self.username = username.isEmpty ? "You" : username
        self.onClose = onClose
    }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let margin = min(26, max(14, width * 0.026))
            VStack(spacing: 0) {
                header.padding(.horizontal, margin)
                ZStack {
                    if let stageError {
                        ContentUnavailableView("Swing Match unavailable", systemImage: "figure.baseball",
                            description: Text(stageError))
                    } else {
                        arena(width: width, margin: margin)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(ink.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .foregroundStyle(paper)
        .statusBarHidden(true)
        .onAppear {
            if let url = match.winner.portraitURL { portrait = UIImage(contentsOfFile: url.path) }
            if let url = match.winner.teamLogoURL { crest = UIImage(contentsOfFile: url.path) }
        }
        .onChange(of: scenePhase) { _, phase in
            clock.setPaused(phase != .active || userPaused || scrubbing, now: CACurrentMediaTime())
        }
        .onChange(of: voiceOver) { _, enabled in
            if enabled && clock.phase == .comparison { transportVisible = true }
        }
        .task(id: ReelPlaybackTask(clock: clock, layout: layout)) {
            guard ready, stageError == nil, clock.pausedAt == nil else { return }
            let duration: Double
            switch clock.phase {
            case .spin: duration = MatchReelTiming.spinDuration
            case .reveal: duration = MatchReelTiming.revealDuration
            case .comparison:
                guard let timeline = overlayTimeline,
                      layout == .splitPreview || layout == .overlayPreview else { return }
                duration = timeline.loopDuration * (layout == .splitPreview ? 1 : 2)
            }
            let remaining = max(0, duration - (CACurrentMediaTime() - clock.startTime))
            do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            guard !Task.isCancelled else { return }
            if clock.phase == .comparison {
                layout = layout == .splitPreview ? .overlayPreview : .split
            } else { advance() }
        }
        .sensoryFeedback(.impact(weight: .heavy), trigger: clock.phase) { _, next in next == .reveal }
    }

    private var header: some View {
        HStack(spacing: 10) {
            if let crest {
                Image(uiImage: crest).resizable().scaledToFit().frame(width: 25, height: 25)
                    .accessibilityHidden(true)
            }
            Text("SWING MATCH").font(display(21))
            Spacer(minLength: 4)
            if ready && stageError == nil {
                switch clock.phase {
                case .spin:
                    action("Show match", icon: "forward.end.fill", id: "skipMatchSpin", perform: advance)
                case .reveal:
                    action("Compare swings", icon: "rectangle.split.2x1", id: "skipMatchReveal", perform: advance)
                case .comparison:
                    action(layout.isSplit ? "3D overlay" : "Side by side",
                           icon: layout.isSplit ? "square.2.layers.3d" : "rectangle.split.2x1",
                           id: "toggle3DOverlay") { layout = layout.toggled }
                    action("Replay match", icon: "arrow.counterclockwise", id: "restartMatchReel", perform: replay)
                }
            }
            Divider().frame(height: 20).padding(.horizontal, 1)
            action("3D replay", icon: "chevron.backward", id: "closeMatchReel", perform: onClose)
        }
        .frame(height: 44)
        .overlay(alignment: .bottom) { Rectangle().fill(.white.opacity(0.12)).frame(height: 1) }
    }

    private func action(_ label: String, icon: String, id: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Label(label, systemImage: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(id == "closeMatchReel" ? paper : lightBlue)
                .padding(.horizontal, 5).frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityIdentifier(id)
    }

    private func arena(width: CGFloat, margin: CGFloat) -> some View {
        let comparing = clock.phase == .comparison
        let rail = min(265, max(168, width * 0.32))
        return GeometryReader { area in
            ZStack {
                Rectangle().fill(LinearGradient(colors: [
                    Color(red: 0.071, green: 0.125, blue: 0.180), Color(red: 0.108, green: 0.199, blue: 0.286)
                ], startPoint: .leading, endPoint: .trailing))
                let generation = round
                MatchReelScene(motion: motion, battingSide: battingSide, match: match, phase: clock.phase,
                               startTime: clock.startTime, pausedAt: clock.pausedAt, split: layout.isSplit,
                               onReady: { sceneReady(for: generation) },
                               onError: { message in if generation == round { stageError = message } },
                               onTimeline: { timeline in if generation == round { overlayTimeline = timeline } },
                               onStageTap: {
                                   guard generation == round, clock.phase == .comparison, !scrubbing else { return }
                                   layout = layout.interactive
                                   withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                                       transportVisible.toggle()
                                   }
                               }, onOrbitStart: { layout = layout.interactive }, resetOrbitID: resetOrbitID)
                    .id(round)
                    .padding(.leading, comparing ? 0 : rail * 0.80)
                    .padding(.top, comparing ? 57 : 0)
                if comparing {
                    if layout.isSplit {
                        Rectangle().fill(.white.opacity(0.20)).frame(width: 1)
                            .padding(.top, 57).accessibilityHidden(true).allowsHitTesting(false)
                    }
                    comparisonHeader(width: width)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .allowsHitTesting(false)
                    if transportVisible, let timeline = overlayTimeline, timeline.duration > 0 {
                        transport(timeline)
                            .frame(maxHeight: .infinity, alignment: .bottom)
                            .transition(.opacity)
                    }
                } else {
                    // Feather the text rail into the studio, leaving the selected actor unobstructed.
                    HStack(spacing: 0) {
                        LinearGradient(colors: [Color(red: 0.063, green: 0.104, blue: 0.15),
                                                Color(red: 0.063, green: 0.104, blue: 0.15).opacity(0.93),
                                                .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: rail * 1.25)
                        Spacer()
                    }
                    HStack {
                        Group {
                            if clock.phase == .reveal { identity(height: area.size.height) }
                            else { scanning(width: rail - margin) }
                        }
                        .frame(width: rail - margin, alignment: .leading)
                        .padding(.leading, margin)
                        Spacer()
                    }
                }
            }
            .clipped()
        }
    }

    private func scanning(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("METS HITTERS").font(mono(10)).tracking(1.4).foregroundStyle(muted)
            Text("MATCHING").font(display(min(59, width * 0.27)))
                .minimumScaleFactor(0.7).lineLimit(1)
            if !ready {
                ProgressView().controlSize(.small).tint(lightBlue)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("matchScanning")
    }

    private func identity(height: CGFloat) -> some View {
        let name = match.winner.name.split(separator: " ", maxSplits: 1)
        let first = name.count > 1 ? String(name[0]).uppercased() : ""
        let last = String(name.last ?? "").uppercased()
        let portraitSize = min(76, height * 0.24)
        return VStack(alignment: .leading, spacing: 4) {
            if let portrait {
                Image(uiImage: portrait).resizable().scaledToFill()
                    .frame(width: portraitSize, height: portraitSize)
                    .background(Color(red: 0.14, green: 0.24, blue: 0.33))
                    .clipShape(Circle()).overlay(Circle().stroke(.white.opacity(0.35), lineWidth: 1))
                    .accessibilityHidden(true).padding(.bottom, 4)
            }
            Text("MATCH LOCKED").font(mono(9)).tracking(0.9)
                .foregroundStyle(ink).padding(.horizontal, 6).padding(.vertical, 3).background(tag)
            VStack(alignment: .leading, spacing: -4) {
                if !first.isEmpty { Text(first).font(display(min(26, height * 0.083))) }
                Text(last).font(display(min(54, height * 0.17)))
                    .lineLimit(1).minimumScaleFactor(0.48)
            }.accessibilityLabel(match.winner.name)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text("\(match.percent)%").font(.system(size: min(31, height * 0.10), weight: .heavy, design: .rounded)).foregroundStyle(lightBlue)
                    .monospacedDigit()
                Text("match").font(.system(size: 15, weight: .bold))
            }.accessibilityLabel("\(match.percent) percent match")
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Matched with \(match.winner.name), \(match.percent) percent match")
        .accessibilityIdentifier("matchWinner")
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.91, anchor: .leading)))
    }

    private func comparisonHeader(width: CGFloat) -> some View {
        let nameFont = Font.system(size: width < 680 ? 18 : 22, weight: .black, design: .rounded)
        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 1) {
                Text("YOUR SWING").font(mono(9)).tracking(1.2).foregroundStyle(muted)
                Text(username).font(nameFont).lineLimit(1).minimumScaleFactor(0.67)
                    .accessibilityIdentifier("matchOverlayUsername")
            }
            .frame(maxWidth: .infinity)
            HStack(spacing: 9) {
                if let portrait {
                    Image(uiImage: portrait).resizable().scaledToFill().frame(width: 34, height: 34)
                        .background(.white.opacity(0.08)).clipShape(Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.28), lineWidth: 1))
                        .overlay(alignment: .bottomTrailing) {
                            if let crest {
                                Image(uiImage: crest).resizable().scaledToFit().padding(1)
                                    .frame(width: 15, height: 15).background(paper, in: Circle())
                            }
                        }
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(match.winner.side == battingSide ? "MATCHED SWING" : "MATCHED SWING · MIRRORED")
                        .font(mono(9)).tracking(0.85).foregroundStyle(lightBlue).lineLimit(1)
                    Text(match.winner.name).font(nameFont).lineLimit(1).minimumScaleFactor(0.72)
                        .accessibilityIdentifier("matchOverlayPlayerName")
                }
                Rectangle().fill(.white.opacity(0.20)).frame(width: 1, height: 29).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: -2) {
                    Text("\(match.percent)%").font(.system(size: 22, weight: .black, design: .rounded))
                        .monospacedDigit().foregroundStyle(lightBlue)
                        .accessibilityLabel("\(match.percent) percent match")
                        .accessibilityIdentifier("matchOverlayPercent")
                    Text("match").font(mono(9)).foregroundStyle(muted).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 5).frame(maxWidth: .infinity)
        }
        .frame(height: 57)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("matchOverlayLegend")
    }

    private func transport(_ timeline: MatchOverlayTimeline) -> some View {
        HStack(spacing: 12) {
            Button {
                userPaused.toggle()
                clock.setPaused(userPaused || scrubbing || scenePhase != .active, now: CACurrentMediaTime())
            } label: {
                Image(systemName: userPaused ? "play.fill" : "pause.fill")
                    .font(.system(size: 17, weight: .bold)).frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(userPaused ? "Play swing comparison" : "Pause swing comparison")
            .accessibilityIdentifier("pauseMatchOverlay")

            TimelineView(.animation(minimumInterval: 1.0 / 30)) { _ in
                let now = clock.pausedAt ?? CACurrentMediaTime()
                let seconds = timeline.seconds(after: now - clock.startTime)
                HStack(spacing: 12) {
                    Text(String(format: "%.2f", seconds))
                        .font(mono(11)).monospacedDigit().foregroundStyle(paper).accessibilityHidden(true)
                    ComparisonSeekSlider(seconds: seconds, duration: timeline.duration, tint: UIColor(lightBlue), seek: { newSeconds in
                        let reference = clock.pausedAt ?? CACurrentMediaTime()
                        clock.startTime = reference - timeline.elapsed(for: newSeconds)
                    }, editingChanged: { editing in
                        scrubbing = editing
                        clock.setPaused(editing || userPaused || scenePhase != .active, now: CACurrentMediaTime())
                    })
                    .frame(maxWidth: .infinity, minHeight: 44)
                    Text(String(format: "%.2f s", timeline.duration))
                        .font(mono(11)).monospacedDigit().foregroundStyle(muted).accessibilityHidden(true)
                }
            }
            Divider().frame(height: 20)
            Button {
                resetOrbitID += 1
            } label: {
                Image(systemName: "view.3d").font(.system(size: 18, weight: .semibold))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Reset camera to open-side view")
            .accessibilityIdentifier("resetMatchOrbit")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 18)
        .background(ink.opacity(0.96))
        .overlay(alignment: .top) { Rectangle().fill(.white.opacity(0.16)).frame(height: 1) }
    }

    private func display(_ size: CGFloat) -> Font { .custom("AvenirNextCondensed-HeavyItalic", size: size) }
    private func mono(_ size: CGFloat) -> Font { .system(size: size, weight: .bold, design: .monospaced) }

    private func sceneReady(for generation: Int) {
        guard round == generation, !ready else { return }
        let now = CACurrentMediaTime()
        ready = true
        clock = ReelClock(phase: reduceMotion ? .reveal : .spin, startTime: now,
                          pausedAt: scenePhase == .active ? nil : now)
    }

    private func advance() {
        guard ready, stageError == nil, clock.phase != .comparison else { return }
        let next: MatchReelPhase = clock.phase == .spin ? .reveal : .comparison
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) {
            clock = ReelClock(phase: next, startTime: CACurrentMediaTime())
            if next == .comparison {
                layout = reduceMotion || voiceOver ? .split : .splitPreview
                transportVisible = voiceOver
            }
        }
        if next == .reveal && UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .announcement, argument: "\(match.winner.name), \(match.percent) percent match")
        }
    }

    private func replay() {
        ready = false
        userPaused = false
        scrubbing = false
        transportVisible = false
        overlayTimeline = nil
        resetOrbitID = 0
        clock = ReelClock()
        round += 1
    }
}

/// Keep the touch target mounted while the presentation freezes or seeks the clock.
/// Accessibility increments move the playhead without entering a touch-drag session.
private struct ComparisonSeekSlider: UIViewRepresentable {
    let seconds: Double
    let duration: Double
    let tint: UIColor
    let seek: (Double) -> Void
    let editingChanged: (Bool) -> Void

    func makeUIView(context: Context) -> Control {
        let slider = Control()
        slider.accessibilityIdentifier = "matchOverlayScrubber"
        slider.accessibilityLabel = "Swing comparison position"
        slider.addTarget(slider, action: #selector(Control.valueDidChange), for: .valueChanged)
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return slider
    }

    func updateUIView(_ slider: Control, context: Context) {
        slider.seek = seek
        slider.editingChanged = editingChanged
        slider.tintColor = tint
        slider.maximumValue = Float(duration)
        if !slider.isTracking { slider.setValue(Float(seconds), animated: false) }
    }

    final class Control: UISlider {
        var seek: (Double) -> Void = { _ in }
        var editingChanged: (Bool) -> Void = { _ in }

        @objc func valueDidChange() { seek(Double(value)) }

        override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            let tracking = super.beginTracking(touch, with: event)
            if tracking { editingChanged(true) }
            return tracking
        }

        override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
            super.endTracking(touch, with: event)
            editingChanged(false)
        }

        override func cancelTracking(with event: UIEvent?) {
            super.cancelTracking(with: event)
            editingChanged(false)
        }

        override var accessibilityValue: String? {
            get { String(format: "%.2f of %.2f seconds", value, maximumValue) }
            set { super.accessibilityValue = newValue }
        }

        override func accessibilityIncrement() {
            setValue(min(maximumValue, value + 0.05), animated: false)
            valueDidChange()
        }

        override func accessibilityDecrement() {
            setValue(max(minimumValue, value - 0.05), animated: false)
            valueDidChange()
        }
    }
}
