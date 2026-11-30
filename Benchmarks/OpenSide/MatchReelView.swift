import SwiftUI
import QuartzCore

enum MatchReelPhase: Hashable { case spin, reveal, comparison }

private enum MatchStoryStage: Int, CaseIterable {
    case spin, reveal, splitPreview, overlayPreview, finalComparison

    var phase: MatchReelPhase {
        switch self {
        case .spin: .spin
        case .reveal: .reveal
        default: .comparison
        }
    }

    var title: String {
        switch self {
        case .spin: "Finding your match"
        case .reveal: "Match reveal"
        case .splitPreview: "Side-by-side preview"
        case .overlayPreview: "Overlay preview"
        case .finalComparison: "Final comparison"
        }
    }
}

enum MatchReelTiming {
    static let spinDuration = 6.42
    static let revealDuration = 3.2
}

/// The native scene and the presentation use the same monotonic clock.
private struct ReelClock: Hashable {
    var stage: MatchStoryStage = .spin
    var startTime = CACurrentMediaTime()
    var pausedAt: CFTimeInterval?
    var phase: MatchReelPhase { stage.phase }
    var elapsed: Double { max(0, (pausedAt ?? CACurrentMediaTime()) - startTime) }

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
    let deadline: Double?
}

struct MatchStoryBackButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.left").font(.system(size: 18, weight: .semibold))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel("Back").accessibilityIdentifier("matchStoryBack")
    }
}

struct MatchReelView: View {
    let motion: BenchmarkMotion
    let battingSide: String
    let match: MetsMatchResult
    let username: String
    let onBack: () -> Void
    let onComplete: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var clock = ReelClock()
    @State private var ready = false
    @State private var userPaused = false
    @State private var scrubbing = false
    @State private var transportVisible = false
    @State private var overlayTimeline: MatchOverlayTimeline?
    @State private var showingOverlay = false
    @State private var finishedSplit = false
    @State private var fullSplitStartsAt = 0.0
    @State private var resetOrbitID = 0
    @State private var stageError: String?
    @State private var portrait: UIImage?
    @State private var crest: UIImage?

    private let ink = Color(red: 0.044, green: 0.063, blue: 0.091)
    private let paper = Color(red: 0.96, green: 0.97, blue: 0.98)
    private let tag = Color(red: 0.09, green: 0.56, blue: 1)
    private let lightBlue = Color(red: 0.52, green: 0.77, blue: 1)
    private let muted = Color(red: 0.70, green: 0.76, blue: 0.82)

    init(motion: BenchmarkMotion, battingSide: String, match: MetsMatchResult, username: String,
         onBack: @escaping () -> Void, onComplete: @escaping () -> Void) {
        self.motion = motion
        self.battingSide = battingSide
        self.match = match
        self.username = username.isEmpty ? "You" : username
        self.onBack = onBack
        self.onComplete = onComplete
    }

    var body: some View {
        let playbackTask = ReelPlaybackTask(clock: clock, deadline: stageDeadline)
        GeometryReader { geometry in
            let width = geometry.size.width
            let margin = min(26, max(14, width * 0.026))
            VStack(spacing: 0) {
                storyProgress.padding(.horizontal, 12).padding(.top, 7)
                header(width: width, margin: margin)
                ZStack {
                    if let stageError {
                        ContentUnavailableView("Swing Match unavailable", systemImage: "figure.baseball",
                            description: Text(stageError))
                    } else {
                        arena(width: width, margin: margin)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if clock.phase == .comparison, transportVisible, let timeline = overlayTimeline {
                    transport(timeline)
                }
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
            if enabled && clock.phase == .comparison {
                if clock.stage != .finalComparison { enter(.finalComparison) }
                transportVisible = true
            }
        }
        .onChange(of: reduceMotion) { _, enabled in
            guard enabled && ready else { return }
            if clock.stage == .spin { enter(.reveal) }
            if clock.stage == .splitPreview || clock.stage == .overlayPreview { enter(.finalComparison) }
        }
        .task(id: playbackTask) {
            guard playbackTask.clock.pausedAt == nil, let deadline = playbackTask.deadline else { return }
            let remaining = max(0, deadline - playbackTask.clock.elapsed)
            do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            guard !Task.isCancelled, playbackTask == ReelPlaybackTask(clock: clock, deadline: stageDeadline) else { return }
            if clock.stage == .finalComparison { finishedSplit = true }
            else { advance() }
        }
        .sensoryFeedback(.impact(weight: .heavy), trigger: clock.phase) { _, next in next == .reveal }
    }

    private var stageDeadline: Double? {
        guard ready, stageError == nil else { return nil }
        switch clock.stage {
        case .spin: return MatchReelTiming.spinDuration
        case .reveal: return MatchReelTiming.revealDuration
        case .splitPreview, .overlayPreview: return overlayTimeline?.loopDuration
        case .finalComparison:
            guard !finishedSplit, !showingOverlay, let timeline = overlayTimeline else { return nil }
            return fullSplitStartsAt + timeline.elapsed(for: timeline.duration)
        }
    }

    private var storyStages: [MatchStoryStage] {
        if reduceMotion { return [.reveal, .finalComparison] }
        if voiceOver { return [.spin, .reveal, .finalComparison] }
        return MatchStoryStage.allCases
    }

    private var storyProgress: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: clock.pausedAt != nil || stageDeadline == nil)) { _ in
            HStack(spacing: 4) {
                ForEach(storyStages, id: \.self) { stage in
                    GeometryReader { tile in
                        Capsule().fill(.white.opacity(0.24))
                            .overlay(alignment: .leading) {
                                Capsule().fill(.white)
                                    .frame(width: tile.size.width * progress(for: stage))
                            }
                    }
                }
            }
        }
        .frame(height: 3)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Swing Match progress")
        .accessibilityValue("\((storyStages.firstIndex(of: clock.stage) ?? 0) + 1) of \(storyStages.count), \(clock.stage.title)")
        .accessibilityIdentifier("matchStoryProgress")
    }

    private func progress(for stage: MatchStoryStage) -> Double {
        if stage.rawValue < clock.stage.rawValue { return 1 }
        guard stage == clock.stage else { return 0 }
        if stage == .finalComparison && finishedSplit { return 1 }
        guard let deadline = stageDeadline else { return 0 }
        let start = stage == .finalComparison ? fullSplitStartsAt : 0
        return min(1, max(0, (clock.elapsed - start) / max(0.001, deadline - start)))
    }

    private func header(width: CGFloat, margin: CGFloat) -> some View {
        ZStack {
            if clock.phase == .comparison { comparisonHeader(width: width) }
            if let crest {
                Image(uiImage: crest).resizable().scaledToFit().frame(width: 37, height: 33)
                    .accessibilityLabel("Mets").accessibilityIdentifier("matchHeaderLogo")
            }
        }
        .frame(maxWidth: .infinity).frame(height: 49)
        .overlay(alignment: .leading) {
            MatchStoryBackButton(action: back).padding(.leading, max(0, margin - 13))
        }
        .overlay(alignment: .bottom) { Rectangle().fill(.white.opacity(0.12)).frame(height: 1) }
    }

    private func action(_ label: String, icon: String, id: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Label(label, systemImage: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(lightBlue)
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
                MatchReelScene(motion: motion, battingSide: battingSide, match: match, phase: clock.phase,
                               startTime: clock.startTime, pausedAt: clock.pausedAt, split: splitVisible,
                               onReady: sceneReady,
                               onError: { stageError = $0 },
                               onTimeline: { overlayTimeline = $0 },
                               onStageTap: {
                                   guard clock.phase == .comparison, !scrubbing else { return }
                                   withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                                       transportVisible.toggle()
                                   }
                               }, resetOrbitID: resetOrbitID)
                    .padding(.leading, comparing ? 0 : rail * 0.80)
                if comparing {
                    if splitVisible {
                        Rectangle().fill(.white.opacity(0.20)).frame(width: 1)
                            .accessibilityHidden(true).allowsHitTesting(false)
                    }
                    if clock.stage == .finalComparison {
                        let toggleWidth: CGFloat = 122
                        Button(action: toggleComparison) {
                            Label(showingOverlay ? "Side by side" : "3D overlay",
                                  systemImage: showingOverlay ? "rectangle.split.2x1" : "square.2.layers.3d")
                                .font(.system(size: 13, weight: .semibold))
                                .frame(width: toggleWidth, height: 36)
                                .background(ink.opacity(0.93), in: Capsule())
                                .overlay { Capsule().strokeBorder(.white.opacity(0.32), lineWidth: 1) }
                                .frame(height: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).accessibilityIdentifier("toggle3DOverlay")
                        .position(x: showingOverlay ? margin + toggleWidth / 2 : area.size.width / 2,
                                  y: showingOverlay ? area.size.height - 27 : area.size.height / 2)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: showingOverlay)

                        if finishedSplit {
                            Button(action: onComplete) {
                                Text("Complete").font(.system(size: 14, weight: .bold))
                                    .padding(.horizontal, 16).frame(minHeight: 36)
                                    .foregroundStyle(ink).background(paper, in: Capsule())
                                    .frame(minHeight: 44).contentShape(Rectangle())
                            }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("completeSwingMatch")
                                .padding(.trailing, margin).padding(.bottom, 5)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                        }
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
                    if ready {
                        action(clock.phase == .spin ? "Show match" : "Compare swings",
                               icon: "chevron.right", id: clock.phase == .spin ? "skipMatchSpin" : "skipMatchReveal",
                               perform: advance)
                            .padding(.trailing, margin).padding(.bottom, 5)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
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
            Spacer().frame(width: 48)
            HStack(spacing: 9) {
                if let portrait {
                    Image(uiImage: portrait).resizable().scaledToFill().frame(width: 34, height: 34)
                        .background(.white.opacity(0.08)).clipShape(Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.28), lineWidth: 1))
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
        .padding(.horizontal, 44)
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
                        let elapsed = timeline.elapsed(for: newSeconds)
                        clock.startTime = reference - elapsed
                        if clock.stage == .finalComparison && !finishedSplit {
                            fullSplitStartsAt = elapsed == 0 ? 0 : timeline.loopDuration
                        }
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

    private var splitVisible: Bool {
        clock.stage == .splitPreview || (clock.stage == .finalComparison && !showingOverlay)
    }

    private func sceneReady() {
        guard !ready else { return }
        ready = true
        enter(reduceMotion ? .reveal : .spin)
    }

    private func advance() {
        guard ready, stageError == nil else { return }
        switch clock.stage {
        case .spin: enter(.reveal)
        case .reveal: enter(reduceMotion || voiceOver ? .finalComparison : .splitPreview)
        case .splitPreview: enter(.overlayPreview)
        case .overlayPreview: enter(.finalComparison)
        case .finalComparison: return
        }
        if clock.stage == .reveal && voiceOver {
            UIAccessibility.post(notification: .announcement, argument: "\(match.winner.name), \(match.percent) percent match")
        }
    }

    private func back() {
        guard ready, stageError == nil else { onBack(); return }
        switch clock.stage {
        case .spin: onBack()
        case .reveal: if reduceMotion { onBack() } else { enter(.spin) }
        case .splitPreview: enter(.reveal)
        case .overlayPreview: enter(.splitPreview)
        case .finalComparison: enter(reduceMotion || voiceOver ? .reveal : .overlayPreview)
        }
    }

    private func enter(_ stage: MatchStoryStage) {
        let now = CACurrentMediaTime()
        userPaused = false
        scrubbing = false
        showingOverlay = false
        finishedSplit = false
        fullSplitStartsAt = 0
        transportVisible = voiceOver && stage.phase == .comparison
        clock = ReelClock(stage: stage, startTime: now, pausedAt: scenePhase == .active ? nil : now)
    }

    private func toggleComparison() {
        showingOverlay.toggle()
        if !showingOverlay && !finishedSplit {
            // Start a full visible pass when returning from overlay before Complete unlocks.
            clock.startTime = clock.pausedAt ?? CACurrentMediaTime()
            fullSplitStartsAt = 0
        }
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
