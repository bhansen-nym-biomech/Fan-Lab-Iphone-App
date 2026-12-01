"""Stage the bounded bat batch bridge against the verified reconstruction adapter."""
from pathlib import Path


def stage_bat_batch_reconstruction(source: str) -> str:
    def replace(before: str, after: str) -> None:
        nonlocal source
        if source.count(before) != 1:
            raise ValueError(f"Unsupported SwingReconstruction batching boundary: {before!r}")
        source = source.replace(before, after)

    replace("    private var observations: [SwingObservation] = []",
            """    private var observations: [SwingObservation] = []
    private var pendingBatFrames: [PendingBatFrame] = []""")

    start = "    public func append(rgb: [UInt8], presentationSeconds: Double) throws -> SwingObservation {"
    replace(start, start + """
        guard pendingBatFrames.isEmpty else { throw SwingReconstructionError.invalidTime }
        try validateFrame(rgb: rgb, presentationSeconds: presentationSeconds)
        let detected = try detector.process(rgb: rgb, width: width, height: height)
        let pose = try bodyObservation(rgb: rgb, presentationSeconds: presentationSeconds, hitter: detected.hitter)
        return commit(pose, bat: detected.bat)
    }

    private func validateFrame(rgb: [UInt8], presentationSeconds: Double) throws {""")
    replace("""        guard presentationSeconds.isFinite,
              observations.last.map({ presentationSeconds > $0.presentationSeconds }) ?? true else {""",
            """        let last = pendingBatFrames.last?.pose ?? observations.last
        guard presentationSeconds.isFinite,
              last.map({ presentationSeconds > $0.presentationSeconds }) ?? true else {""")
    replace("        if let first = observations.first,",
            "        if let first = observations.first ?? pendingBatFrames.first?.pose,")
    replace("        var xy = Array(repeating: [0.0, 0.0], count: 13)", """    }

    private func bodyObservation(rgb: [UInt8], presentationSeconds: Double, hitter: CGRect?) throws -> SwingObservation {
        var xy = Array(repeating: [0.0, 0.0], count: 13)""")
    replace("""        let detected = try detector.process(rgb: rgb, width: width, height: height)
        if let box = detected.hitter {""", "        if let box = hitter {")
    replace("""        if let bat = detected.bat { observe(bat.barrelTip, at: 12) }
        let observation = SwingObservation(presentationSeconds: presentationSeconds, hitterBoxPixels: detected.hitter,
                                           batPixels: detected.bat, xy: xy, valid: valid)
        observations.append(observation)
        return observation""", """        return SwingObservation(presentationSeconds: presentationSeconds, hitterBoxPixels: hitter,
                                batPixels: nil, xy: xy, valid: valid)""")
    signature = "    public func append(uprightBGRA buffer: CVPixelBuffer, presentationSeconds: Double) throws -> SwingObservation {"
    replace(signature, signature + """
        let rgb = try packedRGB(from: buffer)
        return try append(rgb: rgb, presentationSeconds: presentationSeconds)
    }

    private func packedRGB(from buffer: CVPixelBuffer) throws -> [UInt8] {""")
    replace("        let rgb: [UInt8] = try {", "        return try {")
    replace("""        }()
        return try append(rgb: rgb, presentationSeconds: presentationSeconds)""", "        }()")
    replace("        guard observations.count >= 2 else", """        if !pendingBatFrames.isEmpty { _ = try flushBatBatch() }
        guard observations.count >= 2 else""")
    replace("        observations.removeAll(keepingCapacity: true)", """        pendingBatFrames.removeAll(keepingCapacity: true)
        observations.removeAll(keepingCapacity: true)""")
    extension = Path(__file__).with_name("Variants") / "BatBatchReconstruction.swift"
    return source + "\n" + extension.read_text()
