import AVFoundation
import SwiftUI
import UIKit

struct SwingLibraryView: View {
    let entries: [SwingLibrary.Entry]
    let isLoading: Bool
    let message: String?
    let onOpen: (SwingLibrary.Entry) -> Void
    var backupStatus: (SwingLibrary.Entry) -> String? = { _ in nil }
    var onBackUp: ((SwingLibrary.Entry) -> Void)? = nil
    var canBackUp: (SwingLibrary.Entry) -> Bool = { _ in true }
    var onConfigureBackup: (() -> Void)? = nil
    var thumbnailURL: (SwingLibrary.Entry) -> URL? = { _ in nil }
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if entries.isEmpty {
                    if isLoading {
                        ProgressView("Loading swings")
                    } else if let message {
                        ContentUnavailableView("Couldn't load your swings", systemImage: "exclamationmark.triangle",
                                               description: Text(message))
                    } else {
                        ContentUnavailableView("No saved swings yet", systemImage: "figure.baseball",
                                               description: Text("Record a swing or process a Film Room clip to add it here."))
                    }
                } else {
                    List {
                        if let message {
                            Label(message, systemImage: "exclamationmark.triangle")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        ForEach(entries) { entry in
                            HStack(spacing: 14) {
                                replayButton(for: entry)
                                if entry.source == .camera && entry.hasVideo {
                                    backupControl(for: entry)
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Swing Library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let onConfigureBackup {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Cloud backup", systemImage: "icloud", action: onConfigureBackup)
                            .accessibilityIdentifier("swingLibraryConfigureBackup")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("swingLibraryDone")
                }
            }
        }
        .presentationDragIndicator(.visible)
    }

    private func replayButton(for entry: SwingLibrary.Entry) -> some View {
        let isCamera = entry.source == .camera
        let source = isCamera ? "Camera" : "Film Room"
        let side = entry.battingSide == "L" ? "Left-handed" : "Right-handed"
        let detail = entry.hasVideo ? "\(source) · \(side)" : "\(source) · \(side) · 3D replay only"
        let date = entry.capturedAt.formatted(date: .abbreviated, time: .standard)
        return Button { onOpen(entry) } label: {
            HStack(spacing: 12) {
                SwingLibraryThumbnail(url: entry.hasVideo ? thumbnailURL(entry) : nil, duration: entry.duration,
                                      fallbackSymbol: isCamera ? "video.fill" : "film")
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.title).font(.headline).foregroundStyle(.primary)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                    Text(date).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(entry.title), \(detail), \(date)")
        .accessibilityHint("Play saved swing")
        .accessibilityIdentifier("swingLibraryEntry-\(entry.id.uuidString)")
        .contextMenu {
            if isCamera && entry.hasVideo {
                Button("Copy clip reference", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = entry.id.uuidString
                }
            }
        }
    }

    @ViewBuilder private func backupControl(for entry: SwingLibrary.Entry) -> some View {
        let status = backupStatus(entry)
        if let onBackUp, canBackUp(entry) {
            VStack(alignment: .trailing, spacing: 1) {
                if let status {
                    Text(status).font(.caption).foregroundStyle(.secondary)
                }
                Button { onBackUp(entry) } label: {
                    Label("Back up", systemImage: "icloud.and.arrow.up")
                        .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Back up \(entry.title)")
                .accessibilityIdentifier("swingLibraryBackup-\(entry.id.uuidString)")
            }
        } else if let status {
            Text(status).font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct SwingLibraryThumbnail: View {
    let url: URL?
    let duration: Double
    let fallbackSymbol: String
    @State private var image: UIImage?

    private static let cache: NSCache<NSURL, UIImage> = {
        let result = NSCache<NSURL, UIImage>()
        result.countLimit = 48
        result.totalCostLimit = 4 * 1024 * 1024
        return result
    }()

    var body: some View {
        ZStack {
            Rectangle().fill(.tint.opacity(0.12))
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: fallbackSymbol).font(.title3).foregroundStyle(.tint)
            }
        }
        .frame(width: 78, height: 46)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityHidden(true)
        .task(id: url) {
            image = nil
            guard let url, url.isFileURL else { return }
            if let cached = Self.cache.object(forKey: url as NSURL) {
                image = cached
                return
            }
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 192, height: 112)
            let tolerance = CMTime(seconds: 0.15, preferredTimescale: 600)
            generator.requestedTimeToleranceBefore = tolerance
            generator.requestedTimeToleranceAfter = tolerance
            let midpoint = CMTime(seconds: max(0, duration / 2), preferredTimescale: 600)
            guard let (frame, _) = try? await generator.image(at: midpoint), !Task.isCancelled else { return }
            let thumbnail = UIImage(cgImage: frame)
            Self.cache.setObject(thumbnail, forKey: url as NSURL, cost: frame.bytesPerRow * frame.height)
            image = thumbnail
        }
    }
}
