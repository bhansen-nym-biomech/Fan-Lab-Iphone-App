import SwiftUI
import UIKit

struct FavoriteMetBoard: View {
    let library: MetsMatchLibrary
    @ObservedObject var store: FavoriteMetStandings
    let initialReferenceID: String?
    let onChallenge: (MetsMatchPlayer, Bool) -> Void

    @State private var selectedID: String?
    @State private var studying = false
    @State private var showingPractice: Bool

    init(library: MetsMatchLibrary, store: FavoriteMetStandings, initialReferenceID: String? = nil,
         practice: Bool = false, onChallenge: @escaping (MetsMatchPlayer, Bool) -> Void) {
        self.library = library
        self.store = store
        self.initialReferenceID = initialReferenceID
        self.onChallenge = onChallenge
        _showingPractice = State(initialValue: practice)
    }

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
                                     onChallenge: { onChallenge(player, showingPractice) })
                        .id(player.id)
                } else {
                    GeometryReader { geometry in
                        HStack(spacing: 0) {
                            playerList(selected: player)
                                .frame(width: min(240, max(150, geometry.size.width * 0.30)))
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
        let sides = library.players.filter { $0.playerID == player.playerID }.sorted { $0.side < $1.side }
        let versionID = library.boardVersion(practice: showingPractice)
        let rows = store.board(referenceID: player.id, versionID: versionID)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                FavoriteMetPortrait(player: player, size: 65)
                VStack(alignment: .leading, spacing: 3) {
                    Text(player.name).font(.title2.bold()).lineLimit(1).minimumScaleFactor(0.72)
                        .accessibilityIdentifier("challengeTargetName")
                    if sides.count > 1 {
                        HStack(spacing: 3) {
                            ForEach(sides, id: \.id) { reference in
                                Button { selectedID = reference.id } label: {
                                    Text(reference.side == "L" ? "Left-handed" : "Right-handed")
                                        .font(.caption.weight(.semibold)).padding(.horizontal, 9)
                                        .frame(height: 28)
                                        .background(reference.id == player.id ? .white.opacity(0.18) : .clear,
                                                    in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(reference.id == player.id ? .isSelected : [])
                                .accessibilityIdentifier("challengeSide-\(reference.side)")
                            }
                        }
                    } else {
                        Text(player.side == "L" ? "Left-handed swing" : "Right-handed swing")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(LinearGradient(colors: [Color(red: 0.08, green: 0.22, blue: 0.38),
                                                Color(red: 0.04, green: 0.10, blue: 0.17)],
                                       startPoint: .leading, endPoint: .trailing))

            HStack(spacing: 8) {
                Button { studying = true } label: {
                    Label("Study swing", systemImage: "view.3d")
                }
                .buttonStyle(.bordered).accessibilityIdentifier("challengeStudy")
                Button { onChallenge(player, showingPractice) } label: {
                    Label("Try to match", systemImage: "figure.baseball")
                }
                .buttonStyle(.borderedProminent).tint(.blue).accessibilityIdentifier("challengeStart")
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 16).padding(.vertical, 8)

            HStack(spacing: 6) {
                Picker("Leaderboard", selection: $showingPractice) {
                    Text("Live").tag(false)
                    Text("Practice").tag(true)
                }.pickerStyle(.segmented).frame(maxWidth: 150)
                    .accessibilityIdentifier("challengeBoardType")
                Spacer(minLength: 0)
                ChallengeParticipantPicker(store: store)
            }
            .padding(.horizontal, 16)
            Divider().overlay(.white.opacity(0.14)).padding(.horizontal, 16)
            if let failure = store.storageError {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .font(.subheadline).foregroundStyle(.orange)
                    .padding(.horizontal, 16).padding(.vertical, 12)
                Spacer(minLength: 0)
            } else if rows.isEmpty {
                Text(showingPractice ? "No practice scores on this phone. Try a Film Room swing." :
                     "No live scores on this phone. Take the first swing.")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .accessibilityIdentifier("challengeBoardEmpty")
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { row in
                            HStack(spacing: 9) {
                                Text("#\(row.rank)").font(.callout.monospacedDigit().bold())
                                    .foregroundStyle(row.rank == 1 ? Color.orange : Color.secondary)
                                    .frame(minWidth: 32, alignment: .leading)
                                Text(row.participant.name).font(.callout.weight(.medium)).lineLimit(1)
                                Spacer()
                                Text("\(row.best.percent)%").font(.callout.monospacedDigit().bold())
                            }
                            .padding(.vertical, 8)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Rank \(row.rank), \(row.participant.name), \(row.best.percent) percent match")
                            .accessibilityIdentifier("challengeStanding-\(row.participant.id)")
                            Divider().overlay(.white.opacity(0.08))
                        }
                    }.padding(.horizontal, 16)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ChallengeParticipantPicker: View {
    @ObservedObject var store: FavoriteMetStandings
    @State private var adding = false
    @State private var draft = ""
    @State private var failure: String?

    var body: some View {
        Menu {
            ForEach(store.participants) { participant in
                Button { select(participant.name) } label: {
                    if participant.id == store.currentParticipant?.id {
                        Label(participant.name, systemImage: "checkmark")
                    } else {
                        Text(participant.name)
                    }
                }
            }
            Button {
                draft = ""
                adding = true
            } label: {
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
        .alert("Add a player", isPresented: $adding) {
            TextField("Nickname", text: $draft).textInputAutocapitalization(.words)
                .accessibilityIdentifier("challengeNickname")
            Button("Cancel", role: .cancel) {}
            Button("Use nickname") { select(draft) }
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("Couldn't select player", isPresented: Binding(get: { failure != nil },
                                                              set: { if !$0 { failure = nil } })) {
            Button("OK") { failure = nil }
        } message: { Text(failure ?? "") }
    }

    private func select(_ name: String) {
        do { _ = try store.select(name: name) }
        catch { failure = error.localizedDescription }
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
    @State private var playing = false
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
                Button("Try to match", action: onChallenge)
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
