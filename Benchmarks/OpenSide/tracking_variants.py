"""Stage tracking variants against the verified Swift handoff."""

HITTER_LOCATOR_STRIDES = (1, 3, 6, 10)


def _replace(relative: str, source: str, before: str, after: str) -> str:
    if source.count(before) != 1:
        raise ValueError(f"{relative}: unsupported tracking boundary {before!r}")
    return source.replace(before, after)


def apply_bat_compute_policy(source: str, policy: str) -> str:
    if policy == "default":
        return source
    if policy != "cpuAndNeuralEngine":
        raise ValueError(f"Unsupported bat compute policy: {policy}")
    # Copy the caller's configuration so the hitter and all other bat settings are preserved.
    return _replace("Integration/R2Detectors.swift", source,
                    """        locator = try MLModel(contentsOf: hitterURL, configuration: configuration)
        batDetector = try MLModel(contentsOf: batURL, configuration: configuration)""",
                    """        locator = try MLModel(contentsOf: hitterURL, configuration: configuration)
        let batConfiguration = configuration.copy() as! MLModelConfiguration
        batConfiguration.computeUnits = .cpuAndNeuralEngine
        batDetector = try MLModel(contentsOf: batURL, configuration: batConfiguration)""")


def use_buffered_hitter_locator(source: str, *, stride: int, endpoints_only: bool) -> str:
    if stride not in HITTER_LOCATOR_STRIDES[1:]:
        raise ValueError(f"Unsupported buffered hitter locator stride {stride}")
    relative = "Integration/R2Detectors.swift"
    channels = 7 if endpoints_only else 11
    source = _replace(relative, source, "    private var previousJoints: CGRect?",
                      """    private var previousJoints: CGRect?
    private var lastFreshBox: CGRect?
    private var lastBoxImageSize = CGSize.zero
    private var remainingHolds = 0""")
    source = _replace(relative, source, "    public func reset() { previousJoints = nil }", """    public func reset() {
        previousJoints = nil
        lastFreshBox = nil
        lastBoxImageSize = .zero
        remainingHolds = 0
    }""")
    source = _replace(relative, source,
                      """        let hitter = try predict(hitterGeometry.tensor(rgb: rgb), isBat: false)
        let bat = try predict(batGeometry.tensor(rgb: rgb), isBat: true)
        return try decode(hitter: hitter, bat: bat, hitterGeometry: hitterGeometry, batGeometry: batGeometry)""",
                      """        let imageSize = CGSize(width: width, height: height)
        let held = remainingHolds > 0 && lastBoxImageSize == imageSize ? lastFreshBox : nil
        let hitter: MLMultiArray?
        if held == nil {
            hitter = try predict(hitterGeometry.tensor(rgb: rgb), isBat: false)
        } else {
            hitter = nil
        }
        let bat = try predict(batGeometry.tensor(rgb: rgb), isBat: true)
        if let held {
            let pair = try readBat(bat, batGeometry)
            // Expand the last measured box exactly once, and clip the crop to this image.
            let buffered = held.insetBy(dx: -0.05 * held.width, dy: -0.05 * held.height)
                .intersection(CGRect(origin: .zero, size: imageSize))
            remainingHolds -= 1
            return R2Frame(hitter: buffered, bat: pair)
        }
        guard let hitter else { throw R2Error.invalidTensor }
        let frame = try decode(hitter: hitter, bat: bat, hitterGeometry: hitterGeometry, batGeometry: batGeometry)
        lastFreshBox = frame.hitter
        lastBoxImageSize = imageSize
        remainingHolds = frame.hitter == nil ? 0 : MAXIMUM_HOLDS
        return frame""".replace("MAXIMUM_HOLDS", str(stride - 1)))
    return _replace(relative, source,
                    f"""        let batHead = try R2Head(bat, channels: {channels}, count: 12096)
        let pair = decodeBat(batHead, batGeometry)
        return R2Frame(hitter: selectedHitter(body, hitterGeometry), bat: pair)""",
                    f"""        let pair = try readBat(bat, batGeometry)
        return R2Frame(hitter: selectedHitter(body, hitterGeometry), bat: pair)
    }}

    private func readBat(_ bat: MLMultiArray, _ batGeometry: R2Letterbox) throws -> R2BatPair? {{
        let batHead = try R2Head(bat, channels: {channels}, count: 12096)
        return decodeBat(batHead, batGeometry)""")


def use_third_frame_locator(source: str, *, endpoints_only: bool) -> str:
    """Reproduce the original three-frame replay for archived challenge scripts."""
    return use_buffered_hitter_locator(source, stride=3, endpoints_only=endpoints_only)


def add_bat_batch_methods(source: str, *, endpoints_only: bool) -> str:
    channels = 7 if endpoints_only else 11
    if source.count(f"R2Head(bat, channels: {channels}, count: 12096)") != 1:
        raise ValueError("Verified bat output layout differs from the selected model")
    methods = """
// Saved-video batching. The calling stream owns at most four bat inputs and
// preserves source order while hitter identity and RTMPose advance serially.
extension R2Detectors {
    func trackHitter(rgb: [UInt8], width: Int, height: Int) throws -> CGRect? {
        let geometry = R2Letterbox(size: 640, width: width, height: height)
        let raw = try predict(geometry.tensor(rgb: rgb), isBat: false)
        let head = try R2Head(raw, channels: 56, count: 8400)
        return selectedHitter(head, geometry)
    }

    func prepareBatInput(rgb: [UInt8], width: Int, height: Int) throws -> MLFeatureProvider {
        let geometry = R2Letterbox(size: 768, width: width, height: height)
        let tensor = try geometry.tensor(rgb: rgb)
        return try MLDictionaryFeatureProvider(dictionary: ["images": MLFeatureValue(multiArray: tensor)])
    }

    func trackBats(inputs: [MLFeatureProvider], width: Int, height: Int) throws -> [R2BatPair?] {
        guard (1...4).contains(inputs.count) else { throw R2Error.invalidTensor }
        let batch = MLArrayBatchProvider(array: inputs)
        let options = MLPredictionOptions()
        let results = try batDetector.predictions(from: batch, options: options)
        guard results.count == inputs.count else { throw R2Error.invalidTensor }
        let geometry = R2Letterbox(size: 768, width: width, height: height)
        return try (0..<results.count).map { index in
            guard let raw = results.features(at: index).featureValue(for: "output0")?.multiArrayValue else {
                throw R2Error.invalidTensor
            }
            let head = try R2Head(raw, channels: BAT_CHANNEL_COUNT, count: 12096)
            return decodeBat(head, geometry)
        }
    }
}
"""
    return source + methods.replace("BAT_CHANNEL_COUNT", str(channels))


_SERIAL_DETECTORS = """        let hitterGeometry = R2Letterbox(size: 640, width: width, height: height)
        let batGeometry = R2Letterbox(size: 768, width: width, height: height)
        let hitter = try predict(hitterGeometry.tensor(rgb: rgb), isBat: false)
        let bat = try predict(batGeometry.tensor(rgb: rgb), isBat: true)
        return try decode(hitter: hitter, bat: bat, hitterGeometry: hitterGeometry, batGeometry: batGeometry)
    }

    func decode(hitter: MLMultiArray, bat: MLMultiArray, hitterGeometry: R2Letterbox, batGeometry: R2Letterbox) throws -> R2Frame {
        let body = try R2Head(hitter, channels: 56, count: 8400)
        let batHead = try R2Head(bat, channels: 11, count: 12096)
        let pair = decodeBat(batHead, batGeometry)
        return R2Frame(hitter: selectedHitter(body, hitterGeometry), bat: pair)
    }"""

_PARALLEL_DETECTORS = """        return try processWithBody(rgb: rgb, width: width, height: height) { _ in () }.frame
    }

    /// One writer on the bat queue. The owner reads result only after the group's wait.
    private final class BatJob: @unchecked Sendable {
        let work: () throws -> R2BatPair?
        var result: Result<R2BatPair?, Error>?
        init(_ work: @escaping () throws -> R2BatPair?) { self.work = work }
        func run() { result = Result { try work() } }
    }
    private let batQueue = DispatchQueue(label: "MetsMocap.same-frame-bat", qos: .userInitiated)

    func processWithBody<T>(rgb: [UInt8], width: Int, height: Int,
                            bodyForHitter: (CGRect?) throws -> T) throws -> (frame: R2Frame, body: Result<T, Error>) {
        let savedIdentity = previousJoints
        let group = DispatchGroup()
        let job = BatJob { try self.trackBat(rgb: rgb, width: width, height: height) }
        batQueue.async(group: group) { job.run() }
        let hitter = Result { try trackHitter(rgb: rgb, width: width, height: height) }
        let bodyResult = hitter.flatMap { box in Result { try bodyForHitter(box) } }
        group.wait()
        do {
            let box = try hitter.get()
            let pair = try job.result!.get()
            return (R2Frame(hitter: box, bat: pair), bodyResult)
        } catch {
            // In the serial path, failed detections never advance hitter identity.
            previousJoints = savedIdentity
            throw error
        }
    }

    private func trackHitter(rgb: [UInt8], width: Int, height: Int) throws -> CGRect? {
        let hitterGeometry = R2Letterbox(size: 640, width: width, height: height)
        let hitter = try predict(hitterGeometry.tensor(rgb: rgb), isBat: false)
        return try readHitter(hitter, hitterGeometry)
    }

    private func trackBat(rgb: [UInt8], width: Int, height: Int) throws -> R2BatPair? {
        let batGeometry = R2Letterbox(size: 768, width: width, height: height)
        let bat = try predict(batGeometry.tensor(rgb: rgb), isBat: true)
        return try readBat(bat, batGeometry)
    }

    func decode(hitter: MLMultiArray, bat: MLMultiArray, hitterGeometry: R2Letterbox, batGeometry: R2Letterbox) throws -> R2Frame {
        let pair = try readBat(bat, batGeometry)
        return R2Frame(hitter: try readHitter(hitter, hitterGeometry), bat: pair)
    }

    private func readHitter(_ hitter: MLMultiArray, _ hitterGeometry: R2Letterbox) throws -> CGRect? {
        let body = try R2Head(hitter, channels: 56, count: 8400)
        return selectedHitter(body, hitterGeometry)
    }

    private func readBat(_ bat: MLMultiArray, _ batGeometry: R2Letterbox) throws -> R2BatPair? {
        let batHead = try R2Head(bat, channels: 11, count: 12096)
        return decodeBat(batHead, batGeometry)
    }"""

_SERIAL_POSE = """        let detected = try detector.process(rgb: rgb, width: width, height: height)
        if let box = detected.hitter {
            do {
                let joints = try body.predict(rgb: rgb, width: width, height: height, hitterBox: box)"""

_PARALLEL_POSE = """        let (detected, pose) = try detector.processWithBody(rgb: rgb, width: width, height: height) { box -> [RTMPoseJoint]? in
            guard let box else { return nil }
            return try body.predict(rgb: rgb, width: width, height: height, hitterBox: box)
        }
        do {
            if let joints = try pose.get() {"""


def apply_tracking_variant(relative: str, source: str, *, endpoints_only: bool, concurrent: bool) -> str:
    if relative == "Integration/R2Detectors.swift":
        if concurrent:
            source = _replace(relative, source, _SERIAL_DETECTORS, _PARALLEL_DETECTORS)
        if endpoints_only:
            source = _replace(relative, source, "R2Head(bat, channels: 11,", "R2Head(bat, channels: 7,")
            source = _replace(relative, source, "let channel = 5 + 3 * slot",
                              "let channel = (channels == 7 ? 1 : 5) + 3 * slot")
            source = _replace(relative, source,
                              "where head[4,i] > bestScore { bestScore = head[4,i];",
                              "where head[0,i] > bestScore { bestScore = head[0,i];")
    elif concurrent and relative == "Integration/SwingReconstruction.swift":
        source = _replace(relative, source, _SERIAL_POSE, _PARALLEL_POSE)
        source = _replace(relative, source, """            } catch {
                // Hitter identity has already advanced. Discard this partial take so a retry is clean.
                cancel()
                throw error
            }
        }""", """            }
        } catch {
            // Both branches have joined. Discard the failed body take as on the serial path.
            cancel()
            throw error
        }""")
    return source
