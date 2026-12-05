import SwiftUI

struct SwingOperatorRail: View {
    let selected: SwingInputMode
    let select: (SwingInputMode) -> Void
    let hasLeaderboards: Bool
    let openSettings: (() -> Void)?

    var body: some View {
        ZStack(alignment: .trailing) {
            VStack(spacing: 2) {
                destination(.camera, "Capture", "camera.fill", "cameraModeButton")
                destination(.filmRoom, "Film Room", "film.stack", "filmRoomModeButton")
                destination(.library, "Library", "rectangle.stack.fill", "swingLibraryButton")
                if hasLeaderboards {
                    destination(.leaderboards, "Leaderboards", "trophy.fill", "favoriteMetBoardsButton")
                }
            }
            .padding(4)
            .background(.black.opacity(0.78), in: Capsule())
            .overlay { Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 1) }
            if let openSettings {
                VStack {
                    Spacer()
                    SwingSettingsButton(action: openSettings)
                }
            }
        }
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .padding(.vertical, 12)
        .padding(.trailing, 12)
    }

    private func destination(_ mode: SwingInputMode, _ label: String, _ symbol: String, _ id: String) -> some View {
        let active = selected == mode
        return Button { select(mode) } label: {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .semibold))
                .frame(width: 44, height: 44)
                .background(active ? Color(red: 0.15, green: 0.39, blue: 0.92) : .clear, in: Circle())
                .contentShape(Circle())
        }
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

struct SwingSettingsButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "gearshape.fill")
                .font(.system(size: 19, weight: .semibold))
                .frame(width: 48, height: 48)
                .background(.black.opacity(0.78), in: Circle())
                .overlay { Circle().strokeBorder(.white.opacity(0.22), lineWidth: 1) }
        }
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .accessibilityLabel("Settings")
        .accessibilityIdentifier("operatorSettingsButton")
    }
}
