import SwiftUI
import QuartzCore

/// One challenge round. Switching comparison partners never changes the scored target.
struct FavoriteMetComparison: View {
    let motion: BenchmarkMotion
    let battingSide: String
    let target: MetsMatchPlayer
    let targetScore: Double
    let overall: MetsMatchResult
    let username: String
    let personalBest: Double?
    let rank: Int?
    @ObservedObject var competition: FavoriteMetCompetition
    let sharedAttempt: ChallengeAttempt?
    let onBack: () -> Void
    let onRetry: () -> Void
    var isPractice = false
    var onFirst3D: ((Double, Double, Double, ReplayRig) -> Void)?

    @State private var showingClosest = false
    @State private var portrait: UIImage?
    private let blue = Color(red: 0.47, green: 0.77, blue: 1)

    private var reference: MetsMatchPlayer { showingClosest ? overall.winner : target }
    private var isClosest: Bool { target.id == overall.winner.id }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                MatchStoryBackButton(action: onBack)
                if let portrait {
                    Image(uiImage: portrait)
                        .resizable().scaledToFill().frame(width: 36, height: 36)
                        .background(.white.opacity(0.08)).clipShape(Circle())
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("Your match to").font(.caption2).foregroundStyle(.secondary)
                    Text(target.name).font(.headline).lineLimit(1)
                }
                Text("\(Int((targetScore * 100).rounded()))%")
                    .font(.system(size: 27, weight: .heavy, design: .rounded)).foregroundStyle(blue)
                    .accessibilityIdentifier("favoriteTargetPercent")
                Spacer(minLength: 4)
                if let sharedAttempt {
                    competitionStanding(sharedAttempt)
                } else if let personalBest, let rank {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("Personal best \(Int((personalBest * 100).rounded()))%")
                            .font(.subheadline.bold())
                        Text(isPractice ? "#\(rank) on practice board" : "#\(rank) on this board")
                            .font(.caption2).foregroundStyle(.secondary)
                    }.accessibilityIdentifier("favoriteTargetStanding")
                }
                Button("Try again", action: onRetry)
                    .font(.subheadline.bold()).buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("retryFavoriteChallenge")
            }
            .padding(.trailing, 14).frame(height: 52)

            HStack(spacing: 8) {
                if isClosest {
                    Label("Also your closest Met", systemImage: "checkmark")
                        .font(.caption.weight(.semibold)).foregroundStyle(blue)
                } else {
                    Text("Closest Met · \(overall.winner.name) \(overall.percent)%").lineLimit(1)
                    Button(showingClosest ? "Back to target" : "Compare") {
                        showingClosest.toggle()
                    }
                    .buttonStyle(.plain).foregroundStyle(blue).fontWeight(.bold)
                    .padding(.horizontal, 6).frame(minHeight: 32)
                    .accessibilityLabel(showingClosest ? "Compare with target \(target.name)" :
                                            "Compare with closest Met \(overall.winner.name)")
                    .accessibilityIdentifier("compareClosestFavoriteChallenge")
                }
                Spacer()
            }
            .frame(minHeight: 32).font(.caption).padding(.horizontal, 16)
            .background(.white.opacity(0.045))

            FavoriteMetReplayPair(motion: motion, battingSide: battingSide, overall: overall,
                                  reference: reference, username: username,
                                  onFirst3D: showingClosest ? nil : onFirst3D)
                .id(reference.id)
        }
        .foregroundStyle(.white)
        .background(Color(red: 0.043, green: 0.075, blue: 0.11).ignoresSafeArea())
        .preferredColorScheme(.dark).statusBarHidden(true)
        .onAppear {
            if let url = target.portraitURL { portrait = UIImage(contentsOfFile: url.path) }
        }
        .task(id: sharedAttempt?.swingID) {
            guard let attempt = sharedAttempt, competition.isJoined else { return }
            await competition.refresh(referenceID: attempt.referenceID, versionID: attempt.versionID)
        }
    }

    private func competitionStanding(_ attempt: ChallengeAttempt) -> some View {
        let standing = competition.rows(for: attempt.referenceID, versionID: attempt.versionID)
            .first { $0.participantID == attempt.participantID }
        return VStack(alignment: .trailing, spacing: 2) {
            if let standing, standing.score >= attempt.cosine {
                Text("Best \(standing.percent)%").font(.subheadline.bold())
                Text("#\(standing.rank) in competition").font(.caption2).foregroundStyle(.secondary)
            } else {
                Text("Competition").font(.subheadline.bold())
                Text(competition.isJoined ? (competition.status ?? "Updating standings…") : "Join from Leaderboards")
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(2)
            }
        }.accessibilityIdentifier("favoriteCompetitionStanding")
    }
}

private struct FavoriteMetReplayPair: View {
    let motion: BenchmarkMotion
    let battingSide: String
    let overall: MetsMatchResult
    let reference: MetsMatchPlayer
    let username: String
    let onFirst3D: ((Double, Double, Double, ReplayRig) -> Void)?

    @Environment(\.scenePhase) private var scenePhase
    @State private var overlay = false
    @State private var timeline: MatchOverlayTimeline?
    @State private var ready = false
    @State private var error: String?
    @State private var playing = false
    @State private var scrubbing = false
    @State private var startTime: CFTimeInterval = 0
    @State private var pausedAt: CFTimeInterval? = 0
    @State private var resetOrbitID = 0

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                if let error {
                    ContentUnavailableView("Comparison unavailable", systemImage: "figure.baseball",
                                           description: Text(error))
                } else {
                    MatchReelScene(motion: motion, battingSide: battingSide, match: overall,
                                   phase: .comparison, startTime: startTime, pausedAt: pausedAt, split: !overlay,
                                   onReady: { ready = true }, onError: { error = $0 },
                                   onTimeline: { timeline = $0 },
                                   resetOrbitID: resetOrbitID, comparisonReference: reference,
                                   onFirst3D: onFirst3D)
                    if !overlay {
                        Rectangle().fill(.white.opacity(0.12)).frame(width: 1).allowsHitTesting(false)
                    }
                    HStack {
                        stageLabel(username.isEmpty ? "You" : username, color: .white)
                        Spacer()
                        let isMirrored = reference.side != battingSide
                        stageLabel(reference.name + (isMirrored ? " · Mirrored" : ""),
                                   color: Color(red: 0.47, green: 0.77, blue: 1))
                    }
                    .padding(.horizontal, 12).padding(.top, 6).allowsHitTesting(false)
                    if !ready {
                        ProgressView("Loading swings").frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            HStack(spacing: 10) {
                Button {
                    playing.toggle()
                    reconcileClock()
                } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill").frame(width: 42, height: 44)
                }
                .disabled(!ready).accessibilityLabel(playing ? "Pause comparison" : "Play comparison")
                .accessibilityIdentifier("favoriteComparisonPlay")
                if let timeline, ready {
                    TimelineView(.animation(minimumInterval: 1 / 30, paused: pausedAt != nil)) { _ in
                        let now = pausedAt ?? CACurrentMediaTime()
                        let seconds = timeline.seconds(after: now - startTime)
                        HStack(spacing: 8) {
                            Text(String(format: "%.2f s", seconds))
                                .font(.caption2.monospacedDigit()).frame(width: 48, alignment: .leading)
                                .accessibilityHidden(true)
                            ComparisonSeekSlider(seconds: seconds, duration: timeline.duration, tint: .systemBlue,
                                                 seek: { position in
                                startTime = (pausedAt ?? CACurrentMediaTime()) - timeline.elapsed(for: position)
                            }, editingChanged: { editing in
                                scrubbing = editing
                                reconcileClock()
                            })
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                } else { Spacer() }
                Button {
                    overlay.toggle()
                } label: {
                    Label(overlay ? "Side by side" : "Overlay",
                          systemImage: overlay ? "rectangle.split.2x1" : "square.2.layers.3d")
                        .font(.subheadline.weight(.semibold)).frame(minWidth: 100, minHeight: 44)
                }
                .disabled(!ready).accessibilityIdentifier("favoriteComparisonOverlay")
                Button { resetOrbitID += 1 } label: {
                    Image(systemName: "view.3d").frame(width: 42, height: 44)
                }
                .disabled(!ready).accessibilityLabel("Reset camera").accessibilityIdentifier("favoriteComparisonResetOrbit")
            }
            .buttonStyle(.plain).padding(.horizontal, 12).frame(height: 48)
        }
        .onChange(of: scenePhase) { _, _ in reconcileClock() }
    }

    private func stageLabel(_ name: String, color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(name).font(.caption.weight(.semibold)).lineLimit(1)
        }
        .padding(.horizontal, 8).padding(.vertical, 4).background(.black.opacity(0.45), in: Capsule())
    }

    private func reconcileClock() {
        let now = CACurrentMediaTime()
        if playing && !scrubbing && scenePhase == .active {
            if let pausedAt {
                startTime += now - pausedAt
                self.pausedAt = nil
            }
        } else if pausedAt == nil { pausedAt = now }
    }
}
