import SwiftUI
import UIKit

struct FavoriteMetBoard: View {
    let library: MetsMatchLibrary
    @ObservedObject var store: FavoriteMetStandings
    @ObservedObject var competition: FavoriteMetCompetition
    let initialReferenceID: String?
    let onChallenge: (MetsMatchPlayer) -> Void

    @State private var selectedID: String?
    @State private var studying = false
    @Environment(\.scenePhase) private var scenePhase

    private var roster: [MetsMatchPlayer] {
        var seen = Set<String>()
        return library.players.sorted { ($0.name, $0.side) < ($1.name, $1.side) }
            .filter { seen.insert($0.playerID).inserted }
    }

    private var selected: MetsMatchPlayer? {
        library.players.first { $0.id == (selectedID ?? initialReferenceID) }
            ?? roster.first { $0.name == "Francisco Lindor" }
            ?? roster.first
    }

    var body: some View {
        Group {
            if let player = selected {
                if studying {
                    FavoriteMetStudy(player: player, onBack: { studying = false },
                                     onChallenge: { onChallenge(player) })
                        .id(player.id)
                } else {
                    GeometryReader { geometry in
                        HStack(spacing: 0) {
                            playerList(selected: player)
                                .frame(width: min(202, max(135, geometry.size.width * 0.24)))
                            Divider().overlay(.white.opacity(0.14))
                            playerBoard(player)
                        }
                    }
                }
            } else {
                ContentUnavailableView("No Mets swings available", systemImage: "figure.baseball")
            }
        }
        .foregroundStyle(.white)
        .background(Color(red: 0.045, green: 0.077, blue: 0.12))
        .preferredColorScheme(.dark)
    }

    private func playerList(selected: MetsMatchPlayer) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Leaderboards")
                .font(.title3.bold())
                .padding(.horizontal, 14).padding(.vertical, 10)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(roster, id: \.playerID) { player in
                            let active = selected.playerID == player.playerID
                            Button { if !active { selectedID = player.id } } label: {
                                HStack(spacing: 9) {
                                    FavoriteMetPortrait(player: player, size: 37)
                                    Text(player.name).font(.subheadline.weight(.semibold))
                                        .lineLimit(2).multilineTextAlignment(.leading)
                                    Spacer(minLength: 0)
                                    if active {
                                        Image(systemName: "chevron.right").font(.caption2.bold())
                                    }
                                }
                                .padding(.horizontal, 7).frame(minHeight: 45)
                                .background(active ? Color.blue.opacity(0.35) : .clear,
                                            in: RoundedRectangle(cornerRadius: 9))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(player.name)
                            .accessibilityAddTraits(active ? .isSelected : [])
                            .accessibilityIdentifier("challengePlayer-\(player.playerID)")
                            .id(player.playerID)
                        }
                    }.padding(.horizontal, 6).padding(.bottom, 8)
                }
                .onAppear { reader.scrollTo(selected.playerID, anchor: .center) }
            }
        }
    }

    private func playerBoard(_ player: MetsMatchPlayer) -> some View {
        let version = library.boardVersion(practice: false)
        let scores = competition.rows(for: player.playerID, versionID: version)
        let best = scores.first { $0.participantID == store.currentParticipant?.id }
        return GeometryReader { geometry in
            if geometry.size.width >= 435 {
                HStack(spacing: 0) {
                    playerBio(player, personalBest: best?.percent)
                    Divider().overlay(.white.opacity(0.14))
                    standings(player, version: version)
                        .frame(width: min(290, max(175, geometry.size.width * 0.43)))
                }
            } else {
                VStack(spacing: 0) {
                    playerBio(player, personalBest: best?.percent, compact: true)
                        .frame(height: min(geometry.size.height * 0.57, 165))
                    Divider().overlay(.white.opacity(0.14))
                    standings(player, version: version)
                }
            }
        }
        .task(id: scenePhase == .active && competition.isConfigured ? "\(player.playerID)|\(version)" : nil) {
            guard scenePhase == .active, competition.isConfigured else { return }
            while !Task.isCancelled {
                await competition.refresh(referenceID: player.playerID, versionID: version)
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
    }

    private func playerBio(_ player: MetsMatchPlayer, personalBest: Int?, compact: Bool = false) -> some View {
        let sides = library.players.filter { $0.playerID == player.playerID }.sorted { $0.side < $1.side }
        return ScrollView {
            VStack(alignment: .leading, spacing: compact ? 5 : 12) {
                HStack(spacing: 10) {
                    FavoriteMetPortrait(player: player, size: compact ? 38 : 54)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(player.name).font(compact ? .headline : .title3.bold())
                            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("challengeTargetName")
                        if sides.count == 1 {
                            Text(player.side == "L" ? "Left-handed hitter" : "Right-handed hitter")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            HStack(spacing: 4) {
                                ForEach(sides, id: \.id) { reference in
                                    let active = reference.id == player.id
                                    Button { selectedID = reference.id } label: {
                                        Text(reference.side == "L" ? "LHH" : "RHH").font(.caption.bold())
                                            .padding(.horizontal, 7).padding(.vertical, 3)
                                            .background(active ? .white.opacity(0.19) : .clear, in: Capsule())
                                            .padding(.vertical, 4)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(reference.side == "L" ? "Left-handed swing" : "Right-handed swing")
                                    .accessibilityAddTraits(active ? .isSelected : [])
                                    .accessibilityIdentifier("challengeSide-\(reference.side)")
                                }
                            }
                        }
                    }
                }
                Button { studying = true } label: {
                    Label("Study 3D Swing", systemImage: "play.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(minHeight: compact ? 30 : 40)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .foregroundStyle(Color(red: 0.60, green: 0.81, blue: 1))
                .buttonStyle(.plain).accessibilityIdentifier("challengeStudy")

                Button { onChallenge(player) } label: {
                    Label("Try to Match", systemImage: "figure.baseball")
                        .font(.headline).frame(maxWidth: .infinity)
                        .frame(minHeight: compact ? 34 : 44)
                        .background(Color(red: 0.05, green: 0.36, blue: 0.67), in: RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain).accessibilityIdentifier("challengeStart")

                if let personalBest {
                    Text("Your best · \(personalBest)%")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        .accessibilityIdentifier("challengePersonalBest")
                }
            }
            .padding(.horizontal, compact ? 12 : 16).padding(.vertical, compact ? 6 : 14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(LinearGradient(colors: [Color(red: 0.08, green: 0.20, blue: 0.33),
                                            Color(red: 0.045, green: 0.09, blue: 0.14)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
    }

    private func standings(_ player: MetsMatchPlayer, version: String) -> some View {
        let scores = competition.rows(for: player.playerID, versionID: version)
        let hasSnapshot = competition.hasSnapshot(referenceID: player.playerID, versionID: version)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 2) {
                Text("Standings").font(.headline)
                Spacer(minLength: 0)
                if competition.isConfigured {
                    Button {
                        Task { await competition.refresh(referenceID: player.playerID, versionID: version) }
                    } label: {
                        Image(systemName: "arrow.clockwise").font(.caption.bold()).frame(width: 38, height: 40)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Refresh standings")
                    .accessibilityValue(hasSnapshot ? "Standings available" : "Waiting for standings")
                    .accessibilityIdentifier("competitionRefresh")
                }
            }.padding(.horizontal, 10).frame(minHeight: 42)
            Divider().overlay(.white.opacity(0.12))
            if let status = competition.status {
                Text(status).font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.top, 6)
                    .accessibilityIdentifier("competitionStatus")
            }
            if !scores.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(scores, id: \.participantID) { row in
                            let isYou = row.participantID == store.currentParticipant?.id
                            HStack(spacing: 6) {
                                Text("#\(row.rank)").font(.caption.monospacedDigit().bold())
                                    .foregroundStyle(row.rank == 1 ? Color.orange : Color.secondary)
                                Text(row.nickname).font(.subheadline.weight(.semibold)).lineLimit(1)
                                Spacer(minLength: 2)
                                Text("\(row.percent)%").font(.callout.monospacedDigit().bold())
                            }
                            .padding(.horizontal, 10).frame(minHeight: 36)
                            .background(isYou ? Color.blue.opacity(0.21) : Color.clear)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Rank \(row.rank), \(row.nickname), \(row.percent) percent match")
                            .accessibilityIdentifier("competitionStanding-" + row.participantID.uuidString)
                            Divider().overlay(.white.opacity(0.08))
                        }
                    }
                }
            } else if hasSnapshot {
                Text("No scores yet.").font(.subheadline).foregroundStyle(.secondary)
                    .padding(10).accessibilityIdentifier("challengeBoardEmpty")
            } else if !competition.isConfigured {
                Text("Standings unavailable").font(.subheadline).foregroundStyle(.secondary).padding(10)
            } else if competition.status == nil {
                ProgressView("Loading standings").font(.caption).padding(10)
            }
            Spacer(minLength: 0)
            Divider().overlay(.white.opacity(0.12))
            ChallengeParticipantPicker(store: store)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

}

struct ChallengeParticipantPicker: View {
    @ObservedObject var store: FavoriteMetStandings
    var onSelection: () -> Void = {}
    var promptForFirstPlayer = false
    @State private var editing = false
    @State private var existing: ChallengeParticipant?
    @State private var draft = ""
    @State private var hand: HitterHandedness?
    @State private var failure: String?
    @State private var formError: String?
    @FocusState private var editingName: Bool

    var body: some View {
        Menu {
            ForEach(store.participants) { participant in
                Button { select(participant) } label: {
                    if participant.id == store.currentParticipant?.id {
                        Label(participant.name, systemImage: "checkmark")
                    } else {
                        Text(participant.name)
                    }
                }
            }
            if let current = store.currentParticipant {
                Button { edit(current) } label: {
                    Label("Set batting side", systemImage: "figure.baseball")
                }.accessibilityIdentifier("challengeEditParticipant")
            }
            Button { edit(nil) } label: {
                Label("Add player", systemImage: "person.badge.plus")
            }.accessibilityIdentifier("challengeNewParticipant")
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "person.circle.fill")
                Text(store.currentParticipant?.name ?? "Who’s up?").lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2.bold())
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 9).frame(minHeight: 40)
        }
        .accessibilityLabel("Who’s up? \(store.currentParticipant?.name ?? "Choose player")")
        .accessibilityIdentifier("challengeParticipantPicker")
        .onAppear {
            if promptForFirstPlayer, store.participants.isEmpty { edit(nil) }
        }
        .sheet(isPresented: $editing) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Button("Cancel") { editing = false }
                        Spacer()
                        Text(existing == nil ? "Add player" : "Batting side").font(.headline)
                        Spacer()
                        Button("Save", action: save).buttonStyle(.borderedProminent)
                            .disabled(hand == nil || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .accessibilityIdentifier("challengeSavePlayer")
                    }
                    HStack(spacing: 14) {
                        if let existing {
                            Text(existing.name).font(.headline).frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            TextField("Nickname", text: $draft).textFieldStyle(.roundedBorder)
                                .textInputAutocapitalization(.words).autocorrectionDisabled()
                                .submitLabel(.done).focused($editingName)
                                .onSubmit { editingName = false }
                                .accessibilityIdentifier("challengeNickname")
                        }
                        HStack(spacing: 4) {
                            ForEach(HitterHandedness.allCases, id: \.self) { side in
                                Button { hand = side; editingName = false } label: {
                                    Text(side.title).frame(minWidth: 55, minHeight: 40)
                                        .background(hand == side ? Color.blue : .white.opacity(0.12), in: Capsule())
                                }
                                .buttonStyle(.plain).accessibilityAddTraits(hand == side ? .isSelected : [])
                                .accessibilityIdentifier("challengeHand-" + side.rawValue)
                            }
                        }.accessibilityElement(children: .contain).accessibilityLabel("Batting side")
                    }
                    if let formError {
                        Text(formError).foregroundStyle(.orange).font(.caption)
                    } else if existing == nil {
                        Text("This nickname appears beside your scores on the leaderboard.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
            }.scrollDismissesKeyboard(.interactively)
            .presentationDetents([.medium, .large])
            .preferredColorScheme(.dark)
        }
        .alert("Couldn't select player", isPresented: Binding(get: { failure != nil },
                                                              set: { if !$0 { failure = nil } })) {
            Button("OK") { failure = nil }
        } message: { Text(failure ?? "") }
    }

    private func select(_ person: ChallengeParticipant) {
        guard person.handedness != nil else { edit(person); return }
        do { _ = try store.select(name: person.name); onSelection() }
        catch { failure = error.localizedDescription }
    }

    private func edit(_ person: ChallengeParticipant?) {
        existing = person
        draft = person?.name ?? ""
        hand = person?.handedness
        formError = nil
        editing = true
    }

    private func save() {
        guard let hand else { return }
        let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if existing == nil, store.participants.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            formError = "That nickname is already on this phone. Choose the player from the list."
            return
        }
        do {
            _ = try store.select(name: name, handedness: hand)
            editing = false
            onSelection()
        } catch { formError = error.localizedDescription }
    }
}

private struct FavoriteMetPortrait: View {
    let player: MetsMatchPlayer
    let size: CGFloat
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Circle().fill(Color(red: 0.12, green: 0.25, blue: 0.37))
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "person.crop.circle.fill").resizable().scaledToFit()
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size).clipShape(Circle())
        .overlay { Circle().strokeBorder(.white.opacity(0.17), lineWidth: 1) }
        .task(id: player.id) { image = player.portraitURL.flatMap { UIImage(contentsOfFile: $0.path) } }
        .accessibilityHidden(true)
    }
}

private struct FavoriteMetStudy: View {
    let player: MetsMatchPlayer
    let onBack: () -> Void
    let onChallenge: () -> Void
    @State private var time = 0.0
    @State private var playing = true
    @State private var loopStart: Double?
    @State private var loopEnd: Double?
    @State private var resetView = 0

    private var duration: Double { player.motion.time_seconds.last ?? 0 }
    private var loopTitle: String {
        if loopEnd != nil { return "Clear loop" }
        return loopStart == nil ? "Loop from here" : "Loop to here"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button(action: onBack) {
                    Image(systemName: "chevron.left").font(.headline).frame(width: 40, height: 40)
                }
                .accessibilityLabel("Back to leaderboard").accessibilityIdentifier("challengeStudyBack")
                FavoriteMetPortrait(player: player, size: 35)
                Text(player.name).font(.headline).lineLimit(1)
                Text(player.side == "L" ? "LHH" : "RHH").font(.caption.bold()).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button("Try to Match", action: onChallenge)
                    .buttonStyle(.borderedProminent).tint(.blue).accessibilityIdentifier("studyChallengeStart")
            }.padding(.horizontal, 8).padding(.vertical, 2)

            BenchmarkScene(motion: player.motion, time: $time, playing: rendererPlaying, rig: .metsMan,
                           resetViewID: resetView, battingSide: player.side) { _, _, _, _ in }
                .overlay(alignment: .topTrailing) {
                    Button { resetView += 1 } label: {
                        Image(systemName: "scope").font(.body.bold()).frame(width: 40, height: 40)
                            .background(.black.opacity(0.4), in: Circle())
                    }
                    .padding(5).accessibilityLabel("Reset view").accessibilityIdentifier("challengeStudyReset")
                }
            HStack(spacing: 11) {
                Button {
                    if !playing && (time >= (loopEnd ?? duration) || (loopEnd != nil && time < (loopStart ?? 0))) {
                        time = loopStart ?? 0
                    }
                    playing.toggle()
                } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill").frame(width: 40, height: 40)
                }.accessibilityLabel(playing ? "Pause" : "Play").accessibilityIdentifier("challengeStudyPlay")
                Slider(value: $time, in: 0...max(0.001, duration), onEditingChanged: { editing in
                    if editing { playing = false }
                })
                .accessibilityLabel("Swing timeline").accessibilityIdentifier("challengeStudyScrubber")
                Text(String(format: "%.2f s", time)).monospacedDigit().font(.caption).frame(minWidth: 42)
                Button(loopTitle, action: markLoop)
                    .buttonStyle(.bordered).font(.caption.weight(.semibold))
                    .accessibilityIdentifier("challengeStudyLoop")
            }.padding(.horizontal, 12)
        }
        .buttonStyle(.plain)
        .onChange(of: time) { _, current in
            if playing, let start = loopStart, let end = loopEnd, current >= end {
                time = start
            }
        }
    }

    private func markLoop() {
        if loopEnd != nil {
            loopStart = nil
            loopEnd = nil
        } else if let first = loopStart {
            guard abs(first - time) >= 1.0 / 240 else { return }
            loopStart = min(first, time)
            loopEnd = max(first, time)
            time = loopStart ?? 0
            playing = true
        } else {
            loopStart = time
        }
    }

    // The renderer stops itself at the final frame. A loop ending there should wrap as well.
    private var rendererPlaying: Binding<Bool> {
        Binding(get: { playing }, set: { next in
            if !next, let start = loopStart, let end = loopEnd, end == duration {
                time = start
            } else {
                playing = next
            }
        })
    }
}
