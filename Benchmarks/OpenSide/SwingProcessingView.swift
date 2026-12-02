import AVFoundation
import SwiftUI

enum SwingProcessingPhase {
    case savingCapture
    case tracking(frames: Int, total: Int)
    case reconstructing(frames: Int)
    case preparingReplay(frames: Int)

    var title: String {
        switch self {
        case .savingCapture: "Saving capture"
        case .tracking: "Tracking body and bat"
        case .reconstructing: "Reconstructing in 3D"
        case .preparingReplay: "Preparing replay"
        }
    }

    var trackingFraction: Double? {
        switch self {
        case .savingCapture: nil
        case let .tracking(frames, total): Double(frames) / Double(max(1, total))
        case .reconstructing, .preparingReplay: 1
        }
    }

    var frameSummary: String? {
        switch self {
        case .savingCapture: nil
        case let .tracking(frames, total): "\(frames) / \(total) frames"
        case let .reconstructing(frames), let .preparingReplay(frames): "\(frames) frames tracked"
        }
    }
}

struct SwingProcessingPreview {
    let url: URL
    let duration: Double
    let title: String
    var phase: SwingProcessingPhase
}

/// Read one upright frame from the finalized movie, independently of the camera and inference queues.
func swingMidpointFrame(url: URL, duration: Double, maximumSize: CGSize) async throws -> CGImage {
    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = maximumSize
    let tolerance = CMTime(seconds: 0.15, preferredTimescale: 600)
    generator.requestedTimeToleranceBefore = tolerance
    generator.requestedTimeToleranceAfter = tolerance
    let midpoint = CMTime(seconds: max(0, duration / 2), preferredTimescale: 600)
    return try await generator.image(at: midpoint).image
}

struct SwingProcessingView: View {
    let swing: SwingProcessingPreview
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var frame: UIImage?
    @ScaledMetric(relativeTo: .title) private var headingSize: CGFloat = 31
    private let orange = Color(red: 1, green: 0.60, blue: 0.30)

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 540 && geometry.size.width > geometry.size.height
            let layout = wide ? AnyLayout(HStackLayout(spacing: 26)) : AnyLayout(VStackLayout(spacing: 18))
            layout {
                VStack(alignment: .leading, spacing: 12) {
                    Text(swing.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(swing.phase.title)
                        .font(.system(size: min(headingSize, 44), weight: .bold))
                        .foregroundStyle(.white)
                        .accessibilityIdentifier("swingProcessingStage")
                    if let summary = swing.phase.frameSummary {
                        Text(summary).font(.subheadline.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.85))
                            .accessibilityIdentifier("swingProcessingFrames")
                    }
                    if let fraction = swing.phase.trackingFraction {
                        ProgressView(value: fraction)
                            .tint(orange)
                            .accessibilityLabel("Frames tracked")
                    }
                }
                .frame(width: wide ? min(245, geometry.size.width * 0.30) : nil, alignment: .leading)
                .frame(maxWidth: wide ? nil : .infinity, alignment: .leading)
                picture
            }
            .padding(wide ? 22 : 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(LinearGradient(colors: [Color(red: 0.07, green: 0.14, blue: 0.21),
                                            Color(red: 0.015, green: 0.035, blue: 0.06)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing).ignoresSafeArea())
        .task(id: swing.url) {
            frame = nil
            guard let still = try? await swingMidpointFrame(url: swing.url, duration: swing.duration,
                maximumSize: CGSize(width: 1280, height: 720)), !Task.isCancelled else { return }
            frame = UIImage(cgImage: still)
        }
    }

    private var picture: some View {
        ZStack {
            Color(red: 0.08, green: 0.16, blue: 0.23)
            if let frame {
                Image(uiImage: frame).resizable().scaledToFit()
                    .accessibilityLabel("Still from \(swing.title)")
                    .accessibilityIdentifier("processingSwingStill")
            }
            if !reduceMotion { ScoreboardScan(color: orange) }
        }
        .aspectRatio(frame.map { $0.size.width / $0.size.height } ?? 16 / 9, contentMode: .fit)
        .clipped()
        .overlay {
            Canvas { context, size in
                let inset: CGFloat = 5
                let arm: CGFloat = 15
                let trailing = size.width - inset, bottom = size.height - inset
                var brackets = Path()
                brackets.move(to: CGPoint(x: inset, y: inset + arm))
                brackets.addLine(to: CGPoint(x: inset, y: inset))
                brackets.addLine(to: CGPoint(x: inset + arm, y: inset))
                brackets.move(to: CGPoint(x: trailing - arm, y: bottom))
                brackets.addLine(to: CGPoint(x: trailing, y: bottom))
                brackets.addLine(to: CGPoint(x: trailing, y: bottom - arm))
                context.stroke(brackets, with: .color(orange), lineWidth: 2)
            }
            .accessibilityHidden(true).allowsHitTesting(false)
        }
    }
}

private struct ScoreboardScan: View {
    let color: Color
    @State private var sweeping = false

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width * 0.15
            LinearGradient(stops: [.init(color: .clear, location: 0),
                                   .init(color: color.opacity(0.035), location: 0.69),
                                   .init(color: color.opacity(0.27), location: 1)],
                           startPoint: .leading, endPoint: .trailing)
                .overlay(alignment: .trailing) { Rectangle().fill(color).frame(width: 1.5) }
                .frame(width: width)
                .offset(x: width * (sweeping ? 6.8 : -1.05))
        }
        .onAppear {
            withAnimation(.timingCurve(0.43, 0.05, 0.44, 0.95, duration: 2.8).repeatForever(autoreverses: false)) {
                sweeping = true
            }
        }
        .accessibilityHidden(true).allowsHitTesting(false)
    }
}
