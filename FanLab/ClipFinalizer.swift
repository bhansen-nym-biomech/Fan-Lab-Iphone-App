@preconcurrency import AVFoundation

enum ClipFinalizer {
    // All configuration stays in the export operation; cancellation is the only
    // cross-task call and AVFoundation supports cancelExport while exporting.
    private final class Cancellation: @unchecked Sendable {
        let session: AVAssetExportSession
        init(_ session: AVAssetExportSession) { self.session = session }
        func cancel() { session.cancelExport() }
    }
    static func selectTwoSeconds(from source: URL, to destination: URL) async throws {
        let asset = AVURLAsset(url: source)
        let duration = try await asset.load(.duration).seconds
        guard duration >= CapturePolicy.duration else {
            throw NSError(domain: "FanLab.Clip", code: 1, userInfo: [NSLocalizedDescriptionKey:
                String(format: "The camera only captured %.2f seconds. The original was saved; please try again.", duration)])
        }
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw NSError(domain: "FanLab.Clip", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not prepare the two-second clip."])
        }
        export.outputURL = destination
        export.outputFileType = .mov
        export.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: CapturePolicy.duration, preferredTimescale: 600))
        let cancellation = Cancellation(export)
        await withTaskCancellationHandler {
            await export.export()
        } onCancel: { cancellation.cancel() }
        guard export.status == .completed else {
            throw export.error ?? NSError(domain: "FanLab.Clip", code: 3, userInfo: [NSLocalizedDescriptionKey: "The two-second clip could not be finalized."])
        }
        let actual = try await AVURLAsset(url: destination).load(.duration).seconds
        guard abs(actual - CapturePolicy.duration) < 0.005 else {
            throw NSError(domain: "FanLab.Clip", code: 4, userInfo: [NSLocalizedDescriptionKey: "The video could not be trimmed accurately. The original was saved; please try again."])
        }
    }
}
