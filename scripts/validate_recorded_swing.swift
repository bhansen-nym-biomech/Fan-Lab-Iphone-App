// Native macOS validation of the unchanged production processing sources.
// Reproduce with validation/motion5-real/run.sh. This harness supplies only the
// camera metadata type, resource compilation, file I/O, and diagnostic reporting.
import Foundation
import AVFoundation
import CoreML
import CryptoKit
import simd

// Exact metadata-only counterpart of CameraOrientation.swift (which imports UIKit).
struct CameraOrientationSnapshot: Codable, Sendable {
    let interfaceOrientation: String
    let physicalOrientation: String
    let rotationDegrees: Double
    var canvasRotationDegrees: Double = 0
    var source: String = "gravity"
    var previewRotationDegrees: Double? = nil
}

private final class Progress: @unchecked Sendable {
    private let lock = NSLock()
    private var last = -1
    func update(_ value: Double) {
        lock.lock(); defer { lock.unlock() }
        let step = Int(value * 10)
        if step > last { last = step; print("Vision + bat frame processing: \(step * 10)%") }
    }
}

@main
struct ValidateRecordedSwing {
    static let productionFiles = ["CaptureExposure", "PoseModels", "PoseProcessor", "MotionReconstruction", "BatDetector", "BatGeometry", "ClipFinalizer"]
    static func sha256(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }
    static func writeJSON(_ value: Any, to url: URL) throws {
        try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]).write(to: url, options: .atomic)
    }
    static func encoded<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(value).write(to: url, options: .atomic)
    }
    static func fileHashes(_ root: URL) throws -> [String: String] {
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])!
        var output: [String: String] = [:]
        for case let file as URL in enumerator {
            if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                output[String(file.path.dropFirst(root.path.count + 1))] = try sha256(file)
            }
        }
        return output
    }
    static func arguments() throws -> (project: URL, source: URL, output: URL, side: BattingSide) {
        let args = CommandLine.arguments
        func value(_ flag: String, _ fallback: String) -> String {
            guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return fallback }
            return args[index + 1]
        }
        let project = URL(fileURLWithPath: value("--project", URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().path))
        let source = URL(fileURLWithPath: value("--source", "private-data/swing.mp4"))
        let output = URL(fileURLWithPath: value("--output", project.appendingPathComponent("validation/motion5-real").path))
        guard let side = BattingSide(rawValue: value("--side", "L")) else { throw MotionFailure("--side must be L or R") }
        return (project, source, output, side)
    }
    static func prepareResources(project: URL) throws -> [String: Any] {
        guard let resources = Bundle.main.resourceURL else { throw MotionFailure("Run the executable inside its validation .app bundle.") }
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let vendor = project.appendingPathComponent("Vendor")
        let packages = [
            "HittingMotion": vendor.appendingPathComponent("hitting-motion-ios-v1/HittingMotion.mlpackage"),
            "BatEndpoint": vendor.appendingPathComponent("bat-tracking-v1/BatEndpoint.mlpackage")
        ]
        var provenance: [String: Any] = [:]
        for name in packages.keys.sorted() {
            let source = packages[name]!
            let start = ContinuousClock.now
            let hashes = try fileHashes(source)
            if name == "BatEndpoint" {
                let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: vendor.appendingPathComponent("bat-tracking-v1/bat-export.json"))) as! [String: Any]
                let package = manifest["package"] as! [String: Any]
                for file in package["files"] as! [[String: Any]] {
                    let path = file["path"] as! String
                    guard hashes[path] == file["sha256"] as? String else { throw MotionFailure("Bat package checksum mismatch: \(path)") }
                }
            }
            print("Compiling \(name) for native macOS...")
            let compiled = try MLModel.compileModel(at: source)
            let destination = resources.appendingPathComponent(name + ".mlmodelc")
            if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
            try FileManager.default.moveItem(at: compiled, to: destination)
            provenance[name] = ["package": source.path, "sha256ByFile": hashes,
                                "compilationSeconds": HittingMotionEngine.seconds(since: start)]
        }
        for name in ["scaler.json", "schema.json"] {
            let source = vendor.appendingPathComponent("hitting-motion-ios-v1/" + name)
            try Data(contentsOf: source).write(to: resources.appendingPathComponent(name), options: .atomic)
            provenance[name] = try sha256(source)
        }
        return provenance
    }
    static func main() async {
        var output = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        var report: [String: Any] = ["validation": "Native macOS, unchanged production Vision + CoreML + bat geometry pipeline",
                                    "startedUTC": ISO8601DateFormatter().string(from: Date()),
                                    "hostOS": ProcessInfo.processInfo.operatingSystemVersionString,
                                    "isDeviceBenchmark": false, "isAccuracyGroundTruth": false]
        let totalStart = ContinuousClock.now
        var status: Int32 = 0
        do {
            let config = try arguments(); output = config.output
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            if CommandLine.arguments.contains("--prepare-resources") {
                try writeJSON(prepareResources(project: config.project), to: output.appendingPathComponent("resource-provenance.json"))
                // Bundle caches resource lookups. Start a fresh process after adding files.
                return
            }
            let video = output.appendingPathComponent("ReplayFixture.mov")
            for name in ["ReplayFixture.mov", "ReplayFixture.json", "ReplayFixture.motion.json", "raw-bat-detections.json", "motion-input.json"] {
                let file = output.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            }
            report["sourceVideo"] = config.source.path
            report["sourceSHA256"] = try sha256(config.source)
            report["declaredBattingSide"] = config.side.rawValue
            report["sourceSelection"] = "First exactly two seconds, using production ClipFinalizer.selectTwoSeconds"
            var sources: [String: String] = [:]
            for name in productionFiles { sources["FanLab/" + name + ".swift"] = try sha256(config.project.appendingPathComponent("FanLab/" + name + ".swift")) }
            report["productionSourceSHA256"] = sources
            report["models"] = try JSONSerialization.jsonObject(with: Data(contentsOf: output.appendingPathComponent("resource-provenance.json")))
            let prewarmStart = ContinuousClock.now
            try await HittingMotionEngine.shared.prewarm()
            let detector = try await BatModelStore.shared.makeDetector()
            report["combinedModelPrewarmSeconds"] = HittingMotionEngine.seconds(since: prewarmStart)
            let processingStart = ContinuousClock.now
            print("Selecting the production two-second clip...")
            try await ClipFinalizer.selectTwoSeconds(from: config.source, to: video)
            report["trimSeconds"] = HittingMotionEngine.seconds(since: processingStart)
            report["replayVideoSHA256"] = try sha256(video)
            let progress = Progress()
            var pose = try await PoseProcessor.analyze(url: video, captureMode: "Recorded validation video", batDetector: detector) { progress.update($0) }
            report["visionAndBatDetectionSeconds"] = pose.processingSeconds
            pose.processingSeconds = HittingMotionEngine.seconds(since: processingStart)
            pose.battingSide = config.side
            try encoded(pose, to: output.appendingPathComponent("ReplayFixture.json"))
            let raw = pose.batDetections ?? []
            try encoded(raw, to: output.appendingPathComponent("raw-bat-detections.json"))
            let pts = pose.frames.map(\.time)
            let intervals = zip(pts, pts.dropFirst()).map { $1 - $0 }
            var people: [String: Int] = [:]
            for frame in pose.frames { people[String(frame.people), default: 0] += 1 }
            report["pose"] = ["frameCount": pose.frames.count, "detectedFrames": pose.detectedFrames,
                "duration": pose.duration, "width": pose.width, "height": pose.height,
                "displayWidth": pose.displayWidth, "displayHeight": pose.displayHeight,
                "nominalFPS": pose.nominalFPS, "measuredFPS": pose.measuredFPS, "actualPTS": pts,
                "minimumPTSInterval": intervals.min() ?? 0, "maximumPTSInterval": intervals.max() ?? 0,
                "peopleCountHistogram": people, "visibleInputLandmarksPerFrame": pose.frames.map { frame in MotionContract.inputNames.filter { frame.points[$0]?.visible == true }.count }]
            report["rawBat"] = ["frameCount": raw.count, "bothEndpointsUsable": raw.filter { $0.confidence >= 0.25 && $0.tip?.usable == true && $0.knob?.usable == true }.count,
                                 "statusNote": pose.batTrackingNote as Any? ?? NSNull()]
            print("Reconstructing body from real Vision landmarks...")
            let input = try MotionInput.from(pose: pose, side: config.side)
            let inputJSON: [String: Any] = ["xy": input.xy.map { $0.map { $0.map { $0 as Any? ?? NSNull() } } },
                "valid": input.valid, "time_seconds": input.timestamps, "query_time_seconds": input.queryElapsed,
                "video": ["width": input.width, "height": input.height], "batting_side": input.side.rawValue]
            try writeJSON(inputJSON, to: output.appendingPathComponent("motion-input.json"))
            var motion = try await HittingMotionEngine.shared.predict(input)
            let geometryStart = ContinuousClock.now
            motion.batTrack = BatGeometry.reconstruct(detections: raw, pose: pose, motion: motion)
            report["batGeometrySeconds"] = HittingMotionEngine.seconds(since: geometryStart)
            motion.totalProcessingSeconds = HittingMotionEngine.seconds(since: processingStart)
            try encoded(motion, to: output.appendingPathComponent("ReplayFixture.motion.json"))
            report["motion"] = ["queryCount": motion.times.count, "sourceTimeOrigin": motion.sourceTimeOrigin,
                "firstQueryTime": motion.times.first ?? 0, "lastQueryTime": motion.times.last ?? 0,
                "positionCount": motion.positions.count, "basisCount": motion.bases.count, "embeddingCount": motion.embedding.count,
                "inferenceSeconds": motion.inferenceSeconds, "modelLoadSeconds": motion.modelLoadSeconds,
                "preparationSeconds": motion.preparationSeconds, "totalProcessingSeconds": motion.totalProcessingSeconds]
            if let track = motion.batTrack {
                let valid = track.frames.filter { $0.tip != nil && $0.knob != nil }
                var reasons: [String: Int] = [:]
                for frame in track.frames { reasons[frame.status, default: 0] += 1 }
                report["bat3D"] = ["frameCount": track.frames.count, "validFrameCount": valid.count,
                    "validFrameTimes": valid.map(\.time), "statusReasonCounts": reasons,
                    "fitRMSE": track.fitRMSE as Any? ?? NSNull(), "fixedLength": track.length as Any? ?? NSNull(),
                    "maximumEndpointReprojectionResidual": valid.compactMap(\.residual).max() as Any? ?? NSNull(),
                    "cameraCorrespondenceCount": track.camera?.correspondenceCount as Any? ?? NSNull(),
                    "note": track.note, "maximumBodyRMSEGate": BatGeometry.maximumBodyRMSE,
                    "maximumBatRMSEGate": BatGeometry.maximumBatRMSE, "maximumGap": BatGeometry.maximumGap,
                    "smoothingRadius": BatGeometry.smoothingRadius]
                print("Body: \(pose.frames.count) source frames -> \(motion.times.count) queries. Bat: \(valid.count)/\(track.frames.count) valid 3D frames. Fit RMSE: \(track.fitRMSE.map(String.init(describing:)) ?? "unavailable").")
                print(track.note)
            }
            report["status"] = "completed"
        } catch {
            status = 1; report["status"] = "failed"; report["error"] = error.localizedDescription
            print("VALIDATION FAILED: \(error.localizedDescription)")
        }
        report["pipelineWallSecondsExcludingResourceCompilation"] = HittingMotionEngine.seconds(since: totalStart)
        report["finishedUTC"] = ISO8601DateFormatter().string(from: Date())
        do { try writeJSON(report, to: output.appendingPathComponent("summary.json")) }
        catch { print("Could not save summary: \(error)"); status = 1 }
        exit(status)
    }
}
