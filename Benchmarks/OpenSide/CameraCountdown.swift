import AVFoundation
import SwiftUI

enum CameraCaptureCue: Equatable {
    case getReady
    case countdown(Int)
    case recording
}

struct CameraHitterSideControl: View {
    let side: String
    let select: (String) -> Void

    var body: some View {
        HStack(spacing: 0) {
            option("L", title: "LHH", label: "Left-handed hitter")
            option("R", title: "RHH", label: "Right-handed hitter")
        }
        .padding(2)
        .background(.black.opacity(0.8), in: Capsule())
        .overlay { Capsule().strokeBorder(.white.opacity(0.38), lineWidth: 1) }
    }

    private func option(_ value: String, title: String, label: String) -> some View {
        let selected = side == value
        return Button { select(value) } label: {
            Text(title)
                .font(.caption.bold())
                .foregroundStyle(selected ? Color.black : Color.white)
                .frame(minWidth: 50, minHeight: 44)
                .background(selected ? Color.white : Color.clear, in: Capsule())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("captureQuick" + title)
    }
}

/// Preview-only controls. The movie writer receives camera pixel buffers directly.
struct CameraCaptureOverlay: View {
    let cue: CameraCaptureCue?
    let frames: Int
    let soundEnabled: Bool
    let toggleSound: () -> Void
    let cancel: () -> Void

    var body: some View {
        ZStack {
            if case let .countdown(number) = cue {
                Text(verbatim: String(number))
                    .font(.system(size: 98, weight: .heavy, design: .rounded))
                    .monospacedDigit()
                    .frame(width: 130, height: 130)
                    .background(.black.opacity(0.65), in: Circle())
                    .accessibilityLabel("Swing in \(number)")
                    .accessibilityIdentifier("swingCountdownNumber")
            }
            VStack {
                HStack {
                    HStack(spacing: 7) {
                        Circle().fill(statusColor).frame(width: 9, height: 9)
                        Text(statusTitle)
                    }
                    .accessibilityIdentifier("cameraOperatorStatus")
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(.black.opacity(0.7), in: Capsule())
                    Spacer()
                    Text("60 FPS · \(frames / 60) s")
                        .monospacedDigit()
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(.black.opacity(0.7), in: Capsule())
                }
                .font(.subheadline.bold())
                Spacer()
                HStack {
                    if cue == nil {
                        Button(action: toggleSound) {
                            Image(systemName: soundEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
                                .frame(width: 44, height: 44)
                                .background(.black.opacity(0.7), in: Circle())
                        }
                        .accessibilityLabel(soundEnabled ? "Mute countdown tones" : "Enable countdown tones")
                        .accessibilityIdentifier("countdownSound")
                    } else if cue != .recording {
                        Button("Cancel", action: cancel)
                            .font(.subheadline.bold())
                            .padding(.horizontal, 16).frame(minHeight: 44)
                            .background(.black.opacity(0.7), in: Capsule())
                            .accessibilityLabel("Cancel countdown")
                            .accessibilityIdentifier("cancelCameraCountdown")
                        Spacer()
                        if cue == .getReady {
                            Text("Keep the phone in landscape")
                                .font(.subheadline.weight(.semibold))
                                .padding(9).background(.black.opacity(0.7), in: Capsule())
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
            .padding(12)
            .buttonStyle(.plain)
        }
        .overlay {
            if cue == .recording {
                Text("SWING\(Text("!").foregroundStyle(Color(red: 0.47, green: 0.77, blue: 1)))")
                    .font(.system(size: 58, weight: .heavy).width(.condensed))
                    .tracking(-1.5)
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.55), radius: 2, y: 2)
                    .padding(.horizontal, 13)
                    .background {
                        Capsule().fill(Color(red: 0.045, green: 0.09, blue: 0.15).opacity(0.94))
                            .blur(radius: 12)
                    }
                    .accessibilityLabel("SWING!")
                    .accessibilityIdentifier("swingRecordingCue")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea(.container)
                    .allowsHitTesting(false)
            }
        }
        .foregroundStyle(.white)
    }

    private var statusTitle: String {
        switch cue {
        case nil: return "READY"
        case .getReady: return "GET SET"
        case .countdown: return "COUNTDOWN"
        case .recording: return "REC"
        }
    }

    private var statusColor: Color {
        switch cue {
        case nil: return .green
        case .getReady, .countdown: return .yellow
        case .recording: return .red
        }
    }
}

/// Preload both short tones before the countdown, so encoding doesn't initialize audio.
@MainActor
final class CameraCountdownSounds {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let tick: AVAudioPCMBuffer
    private let go: AVAudioPCMBuffer

    init?() {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1),
              let tick = Self.tone(format: format, hz: 650, seconds: 0.085),
              let go = Self.tone(format: format, hz: 1050, seconds: 0.18) else { return nil }
        self.tick = tick
        self.go = go
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.prepare()
        do { try engine.start() } catch { return nil }
        player.play()
    }

    func play(start: Bool = false) {
        guard engine.isRunning else { return }
        player.scheduleBuffer(start ? go : tick, at: nil, options: .interrupts)
    }

    func stop() {
        player.stop()
        engine.stop()
    }

    private static func tone(format: AVAudioFormat, hz: Double, seconds: Double) -> AVAudioPCMBuffer? {
        let count = AVAudioFrameCount(seconds * format.sampleRate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
              let channel = buffer.floatChannelData?[0] else { return nil }
        buffer.frameLength = count
        for frame in 0..<Int(count) {
            let t = Double(frame) / format.sampleRate
            let fade = min(1, t / 0.008, (seconds - t) / 0.012)
            channel[frame] = Float(0.27 * fade * sin(2 * .pi * hz * t))
        }
        return buffer
    }
}
