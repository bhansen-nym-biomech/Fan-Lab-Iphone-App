import SwiftUI
import SceneKit
import simd

// Indices are the output.joint_order in the supplied model schema. Edges below
// are this app's anatomical display topology (the schema has no output edges).
// Joint* helper nodes remain in the chain; they are not extra observations.
enum MotionSkeleton {
    static let names = [
        "Hips", "JointSpine", "Spine", "Neck", "JointHead", "Head",
        "JointLeftUpperArm", "LeftUpperArm", "LeftForearm", "LeftWrist", "LeftHand",
        "JointRightUpperArm", "RightUpperArm", "RightForearm", "RightWrist", "RightHand",
        "JointLeftThigh", "LeftThigh", "LeftShin", "LeftAnkle", "LeftFoot",
        "JointRightThigh", "RightThigh", "RightShin", "RightAnkle", "RightFoot"
    ]
    static let edges: [(Int, Int)] = [
        (0, 1), (1, 2), (2, 3), (3, 4), (4, 5),
        (3, 6), (6, 7), (7, 8), (8, 9), (9, 10),
        (3, 11), (11, 12), (12, 13), (13, 14), (14, 15),
        (0, 16), (16, 17), (17, 18), (18, 19), (19, 20),
        (0, 21), (21, 22), (22, 23), (23, 24), (24, 25)
    ]
    // Proper rotation (determinant +1), not a reflection: field x toward first
    // base -> scene +x; field y toward pitcher -> scene -z; field z up -> scene +y.
    static func scenePoint(_ field: SIMD3<Float>) -> SIMD3<Float> { SIMD3(field.x, field.z, -field.y) }

    static func framePair(at time: Double, times: [Double]) -> (lower: Int, upper: Int, fraction: Float)? {
        guard time.isFinite, !times.isEmpty else { return nil }
        if time <= times[0] { return (0, 0, 0) }
        if time >= times[times.count - 1] { return (times.count - 1, times.count - 1, 0) }
        var low = 0, high = times.count - 1
        while high - low > 1 {
            let middle = (low + high) / 2
            if times[middle] <= time { low = middle } else { high = middle }
        }
        let span = times[high] - times[low]
        guard span > 0 else { return nil }
        return (low, high, Float((time - times[low]) / span))
    }

    // Interpolation is solely a rendering operation between inferred outputs.
    // It neither fills the detector input nor changes the source timestamps.
    static func points(at time: Double, times: [Double], positions: [Float]) -> [SIMD3<Float>] {
        guard positions.count == times.count * names.count * 3,
              let pair = framePair(at: time, times: times) else { return [] }
        return (0..<names.count).map { joint in
            let a = pair.lower * 78 + joint * 3, b = pair.upper * 78 + joint * 3
            let first = SIMD3(positions[a], positions[a + 1], positions[a + 2])
            let second = SIMD3(positions[b], positions[b + 1], positions[b + 2])
            return scenePoint(first + (second - first) * pair.fraction)
        }
    }
}

// SceneKit renders off the main thread. Claim the first visible render under a
// lock, then report readiness and report scene readiness on main exactly once.
private final class MotionFirstRender: NSObject, SCNSceneRendererDelegate {
    private let lock = NSLock()
    private var armed = false
    private var reported = false
    weak var surface: MotionSceneSurface?
    func arm() { lock.lock(); armed = true; lock.unlock() }
    func renderer(_ renderer: any SCNSceneRenderer, didRenderScene scene: SCNScene, atTime time: TimeInterval) {
        lock.lock()
        let report = armed && !reported
        if report { reported = true }
        lock.unlock()
        if report { Task { @MainActor [weak surface] in surface?.firstFrameRendered() } }
    }
}

@MainActor
final class MotionSceneSurface: UIView {
    private let sceneView = SCNView()
    private let scene = SCNScene()
    private let camera = SCNNode()
    private let renderObserver = MotionFirstRender()
    private let motion: ReconstructedMotion
    private var jointNodes: [SCNNode] = []
    private var boneNodes: [SCNNode] = []
    private var target = SIMD3<Float>(repeating: 0)
    private var radius: Float = 1
    private(set) var orbitState = MotionCameraState()
    private var batScene: BatScene?
    private var kinatrax: KinaTraxDisplay?
    private let jointsRoot = SCNNode()
    private(set) var displayedTime: Double = 0
    var cameraTransform: simd_float4x4 { camera.simdTransform }
    var orbitTarget: SIMD3<Float> { target }
    private var pinchStart: Float = 1
    private var lastReset = 0
    private var didReportReady = false
    var onReady: (() -> Void)?

    init(motion: ReconstructedMotion) {
        self.motion = motion
        super.init(frame: .zero)
        backgroundColor = UIColor(red: 0.035, green: 0.06, blue: 0.085, alpha: 1)
        sceneView.backgroundColor = backgroundColor
        sceneView.antialiasingMode = .multisampling4X
        sceneView.preferredFramesPerSecond = 60
        sceneView.autoenablesDefaultLighting = false
        sceneView.allowsCameraControl = false
        sceneView.scene = scene
        renderObserver.surface = self; sceneView.delegate = renderObserver
        addSubview(sceneView)
        buildScene()
        let pan = UIPanGestureRecognizer(target: self, action: #selector(orbit(_:)))
        pan.maximumNumberOfTouches = 1
        sceneView.addGestureRecognizer(pan)
        sceneView.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(dolly(_:))))
        sceneView.isAccessibilityElement = true
        sceneView.accessibilityLabel = "Estimated 3D swing. Drag to orbit, pinch to zoom."
        sceneView.accessibilityIdentifier = "motionScene"
        sceneView.accessibilityTraits = .image
        render(at: motion.times.first ?? 0, reset: 0)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, !didReportReady { renderObserver.arm(); sceneView.isPlaying = true }
        else if window == nil { sceneView.isPlaying = false }
    }
    override func layoutSubviews() { super.layoutSubviews(); sceneView.frame = bounds; updateCamera() }
    fileprivate func firstFrameRendered() {
        guard !didReportReady else { return }
        didReportReady = true
        sceneView.isPlaying = false
        updateAccessibility()
        onReady?()
    }
    func detach() { sceneView.isPlaying = false; sceneView.delegate = nil; onReady = nil }

    private func buildScene() {
        var minimum = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maximum = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for index in stride(from: 0, to: motion.positions.count - 2, by: 3) {
            let point = MotionSkeleton.scenePoint(SIMD3(motion.positions[index], motion.positions[index + 1], motion.positions[index + 2]))
            if point.x.isFinite && point.y.isFinite && point.z.isFinite {
                minimum = simd_min(minimum, point); maximum = simd_max(maximum, point)
            }
        }
        if minimum.x.isFinite, minimum.x < .greatestFiniteMagnitude {
            target = MotionCamera.bodyCenter(motion)
            radius = max(0.25, max(simd_length(maximum - target), simd_length(minimum - target)))
        } else { minimum = SIMD3(-0.5, -1, -0.5); maximum = SIMD3(0.5, 1, 0.5) }
        let bodyHeight = max(0.5, maximum.y - minimum.y)
        let jointRadius = CGFloat(bodyHeight * 0.012)
        kinatrax = try? KinaTraxDisplay()
        if let kinatrax { scene.rootNode.addChildNode(kinatrax.root) }
        scene.rootNode.addChildNode(jointsRoot)
        if let track = motion.displayBatTrack {
            batScene = BatScene(track: track, bodyHeight: bodyHeight, interpolate: motion.bodyBat != nil)
            scene.rootNode.addChildNode(batScene!.root)
            for frame in track.frames {
                for point in [frame.tip, frame.knob].compactMap({ $0 }) {
                    radius = max(radius, simd_distance(MotionSkeleton.scenePoint(point), target))
                }
            }
        }
        for index in MotionSkeleton.names.indices {
            let sphere = SCNSphere(radius: jointRadius * (MotionSkeleton.names[index].hasPrefix("Joint") ? 0.7 : 1))
            sphere.segmentCount = 12
            sphere.firstMaterial = material(color(for: index))
            let node = SCNNode(geometry: sphere)
            jointsRoot.addChildNode(node); jointNodes.append(node)
        }
        for (_, end) in MotionSkeleton.edges {
            let cylinder = SCNCylinder(radius: jointRadius * 0.56, height: 1)
            cylinder.radialSegmentCount = 8
            cylinder.firstMaterial = material(color(for: end))
            let node = SCNNode(geometry: cylinder)
            jointsRoot.addChildNode(node); boneNodes.append(node)
        }
        let groundY = minimum.y - Float(jointRadius) * 2
        let span = max(radius * 1.4, 1)
        let gridColor = UIColor(white: 0.48, alpha: 0.52)
        for line in -4...4 {
            let offset = Float(line) * span / 4
            addLine(SIMD3(target.x - span, groundY, target.z + offset), SIMD3(target.x + span, groundY, target.z + offset), color: gridColor, thickness: bodyHeight * 0.0009)
            addLine(SIMD3(target.x + offset, groundY, target.z - span), SIMD3(target.x + offset, groundY, target.z + span), color: gridColor, thickness: bodyHeight * 0.0009)
        }
        // A reference world, not a measured physical ground plane. The arrow is
        // the model's +field-y direction and does not follow the camera orbit.
        let arrowOrigin = SIMD3(target.x, groundY, target.z)
        let arrowEnd = arrowOrigin + SIMD3(0, 0, -span * 0.8)
        let arrowColor = UIColor.systemMint.withAlphaComponent(0.45)
        addLine(arrowOrigin, arrowEnd, color: arrowColor, thickness: bodyHeight * 0.0014)
        addLine(arrowEnd, arrowEnd + SIMD3(-span * 0.09, 0, span * 0.13), color: arrowColor, thickness: bodyHeight * 0.0014)
        addLine(arrowEnd, arrowEnd + SIMD3(span * 0.09, 0, span * 0.13), color: arrowColor, thickness: bodyHeight * 0.0014)
        camera.camera = SCNCamera(); camera.camera?.fieldOfView = 44
        camera.camera?.wantsExposureAdaptation = false
        camera.camera?.zNear = Double(max(0.001, radius / 100)); camera.camera?.zFar = Double(radius * 50)
        scene.rootNode.addChildNode(camera); sceneView.pointOfView = camera
        buildLighting()
        updateCamera()
    }
    private func buildLighting() {
        // Low ambient preserves curvature; camera-relative key/fill/rim keep
        // the genuine mesh readable during orbit without exposure adaptation.
        let ambient = SCNNode(); ambient.name = "Soft ambient fill"
        ambient.light = SCNLight(); ambient.light?.type = .ambient
        ambient.light?.intensity = 110
        ambient.light?.color = UIColor(red: 0.82, green: 0.88, blue: 1, alpha: 1)
        scene.rootNode.addChildNode(ambient)
        func directional(_ name: String, from direction: SIMD3<Float>, intensity: CGFloat, color: UIColor) {
            let light = SCNNode(); light.name = name; light.light = SCNLight()
            light.light?.type = .directional; light.light?.intensity = intensity; light.light?.color = color
            light.simdOrientation = simd_quatf(from: SIMD3<Float>(0, 0, -1), to: simd_normalize(-direction))
            camera.addChildNode(light)
        }
        directional("Warm upper-left key", from: SIMD3(-3, 4, 5), intensity: 650,
                    color: UIColor(red: 1, green: 0.95, blue: 0.87, alpha: 1))
        directional("Soft cool fill", from: SIMD3(4, 1, 3), intensity: 150,
                    color: UIColor(red: 0.72, green: 0.83, blue: 1, alpha: 1))
        directional("Cool edge light", from: SIMD3(3, 2, -4), intensity: 360,
                    color: UIColor(red: 0.80, green: 0.89, blue: 1, alpha: 1))
    }
    private func material(_ color: UIColor) -> SCNMaterial {
        let value = SCNMaterial(); value.diffuse.contents = color
        value.lightingModel = .blinn; value.specular.contents = UIColor(white: 0.35, alpha: 1)
        value.shininess = 0.3
        return value
    }
    private func color(for index: Int) -> UIColor {
        if (6...10).contains(index) || (16...20).contains(index) { return .systemMint }
        if (11...15).contains(index) || (21...25).contains(index) { return UIColor(red: 0.95, green: 0.73, blue: 0.40, alpha: 1) }
        return UIColor(red: 0.86, green: 0.93, blue: 0.94, alpha: 1)
    }
    private func addLine(_ a: SIMD3<Float>, _ b: SIMD3<Float>, color: UIColor, thickness: Float) {
        let geometry = SCNCylinder(radius: CGFloat(thickness), height: CGFloat(simd_distance(a, b)))
        geometry.radialSegmentCount = 6; geometry.firstMaterial = material(color)
        let node = SCNNode(geometry: geometry)
        positionBone(node, from: a, to: b); scene.rootNode.addChildNode(node)
    }
    private func positionBone(_ node: SCNNode, from a: SIMD3<Float>, to b: SIMD3<Float>) {
        let delta = b - a, length = simd_length(delta)
        node.isHidden = !length.isFinite || length < 0.00001
        guard !node.isHidden else { return }
        node.simdPosition = (a + b) / 2
        node.simdOrientation = simd_quatf(from: SIMD3(0, 1, 0), to: delta / length)
        (node.geometry as? SCNCylinder)?.height = CGFloat(length)
    }
    func render(at time: Double, reset: Int, style: MotionVisualStyle = .joints) {
        let points = MotionSkeleton.points(at: time, times: motion.times, positions: motion.positions)
        guard points.count == jointNodes.count else { return }
        displayedTime = time
        SCNTransaction.begin(); SCNTransaction.animationDuration = 0; SCNTransaction.disableActions = true
        kinatrax?.update(at: time, points: points, motion: motion)
        batScene?.render(at: time)
        kinatrax?.root.isHidden = style != .skeleton
        jointsRoot.isHidden = style != .joints && kinatrax != nil
        for (node, point) in zip(jointNodes, points) {
            node.isHidden = !(point.x.isFinite && point.y.isFinite && point.z.isFinite)
            if !node.isHidden { node.simdPosition = point }
        }
        for (index, edge) in MotionSkeleton.edges.enumerated() { positionBone(boneNodes[index], from: points[edge.0], to: points[edge.1]) }
        if reset != lastReset { lastReset = reset; orbitState = MotionCameraState(); updateCamera() }
        SCNTransaction.commit()
        updateAccessibility()
    }
    private func updateCamera() {
        let aspect = Float(max(bounds.width, 1) / max(bounds.height, 1))
        SCNTransaction.begin(); SCNTransaction.disableActions = true
        camera.simdTransform = orbitState.transform(target: target, radius: radius, aspect: aspect)
        SCNTransaction.commit()
        updateAccessibility()
    }
    private func updateAccessibility() {
        sceneView.accessibilityValue = String(format: "Pose %.6f; camera %.6f %.6f %.6f; roll %.6f", displayedTime,
            orbitState.yaw, orbitState.pitch, orbitState.zoom, camera.simdTransform.columns.0.y)
    }
    func orbit(horizontal: Float, vertical: Float) {
        orbitState.orbit(horizontal: horizontal, vertical: vertical); updateCamera()
    }
    @objc private func orbit(_ gesture: UIPanGestureRecognizer) {
        let change = gesture.translation(in: sceneView); gesture.setTranslation(.zero, in: sceneView)
        orbit(horizontal: Float(change.x), vertical: Float(change.y))
    }
    @objc private func dolly(_ gesture: UIPinchGestureRecognizer) {
        if gesture.state == .began { pinchStart = orbitState.zoom }
        orbitState.setZoom(pinchStart / Float(max(gesture.scale, 0.01))); updateCamera()
    }
}

@MainActor
final class ReplayComparisonSurface: UIView {
    let motionSurface: MotionSceneSurface
    private let video = UIView()
    private let imageLayer = CALayer()
    let detectionOverlay = DetectionOverlayView()
    private let pose: PoseResult?
    private let fixture: Bool
    private let videoLabel = UILabel()
    private let motionLabel = UILabel()
    private weak var replay: SynchronizedReplayModel?
    private var style: MotionVisualStyle = .joints
    private var reset = 0

    init(motion: ReconstructedMotion, replay: SynchronizedReplayModel, fixture: Bool, pose: PoseResult? = nil) {
        self.pose = pose
        self.fixture = fixture
        self.replay = replay
        motionSurface = MotionSceneSurface(motion: motion)
        super.init(frame: .zero)
        video.backgroundColor = .black
        video.isAccessibilityElement = true
        video.accessibilityIdentifier = "replayVideo"
        video.accessibilityLabel = fixture ? "Synthetic timing test video" : "Original recorded video"
        video.accessibilityTraits = .image
        imageLayer.contentsGravity = .resizeAspect
        video.layer.addSublayer(imageLayer)
        video.addSubview(detectionOverlay)
        videoLabel.text = fixture ? "Synthetic test video" : "Recorded video · raw 2D"
        motionLabel.text = motion.bodyBat != nil ? "Estimated 3D · body and bat" : (motion.batTrack?.frames.contains(where: { $0.tip != nil }) == true ? "Estimated 3D · bat depth estimated" : "Estimated 3D")
        for label in [videoLabel, motionLabel] {
            label.font = .systemFont(ofSize: 12, weight: .semibold)
            label.textColor = UIColor.white.withAlphaComponent(0.7)
            addSubview(label)
        }
        addSubview(video); addSubview(motionSurface)
        motionSurface.onReady = { [weak replay] in replay?.sceneReady() }
        replay.onFrame = { [weak self] frame in self?.present(frame) }
        if let frame = replay.frame { present(frame) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layoutSubviews() {
        super.layoutSubviews()
        let gap: CGFloat = 12, header: CGFloat = 22
        let landscape = bounds.width > bounds.height
        let first: CGRect, second: CGRect
        if landscape {
            let width = (bounds.width - gap) / 2
            first = CGRect(x: 0, y: 0, width: width, height: bounds.height)
            second = CGRect(x: width + gap, y: 0, width: width, height: bounds.height)
        } else {
            let height = (bounds.height - gap) / 2
            first = CGRect(x: 0, y: 0, width: bounds.width, height: height)
            second = CGRect(x: 0, y: height + gap, width: bounds.width, height: height)
        }
        videoLabel.frame = CGRect(x: first.minX + 6, y: first.minY, width: first.width - 12, height: header)
        motionLabel.frame = CGRect(x: second.minX + 6, y: second.minY, width: second.width - 12, height: header)
        video.frame = CGRect(x: first.minX, y: first.minY + header, width: first.width, height: max(1, first.height - header))
        motionSurface.frame = CGRect(x: second.minX, y: second.minY + header, width: second.width, height: max(1, second.height - header))
        CATransaction.begin(); CATransaction.setDisableActions(true)
        imageLayer.frame = video.bounds
        detectionOverlay.frame = video.bounds
        CATransaction.commit()
    }
    func configure(style: MotionVisualStyle, reset: Int, showDetections: Bool = true) {
        detectionOverlay.enabled = showDetections
        videoLabel.text = fixture ? "Synthetic test video" : (showDetections ? "Recorded video · raw 2D" : "Recorded video")
        guard style != self.style || reset != self.reset else { return }
        self.style = style; self.reset = reset
        if let frame = replay?.frame { motionSurface.render(at: frame.motionTime, reset: reset, style: style) }
    }
    private func present(_ frame: SynchronizedVideoFrame) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        imageLayer.contents = frame.image
        detectionOverlay.present(sourcePTS: frame.sourcePTS, imageSize: CGSize(width: frame.image.width, height: frame.image.height), pose: pose)
        motionSurface.render(at: frame.motionTime, reset: reset, style: style)
        CATransaction.commit()
        video.accessibilityValue = String(format: "Source PTS %.6f; pose %.6f; 2D observation %@", frame.sourcePTS, frame.motionTime, detectionOverlay.displayedBodyPTS.map { String(format: "%.6f", $0) } ?? "missing")
    }
    func detach() { replay?.onFrame = nil; motionSurface.detach() }
}

private struct ReplayComparison: UIViewRepresentable {
    let motion: ReconstructedMotion
    let replay: SynchronizedReplayModel
    let fixture: Bool
    let pose: PoseResult
    let showDetections: Bool
    let style: MotionVisualStyle
    let reset: Int
    func makeUIView(context: Context) -> ReplayComparisonSurface {
        ReplayComparisonSurface(motion: motion, replay: replay, fixture: fixture, pose: pose)
    }
    func updateUIView(_ view: ReplayComparisonSurface, context: Context) { view.configure(style: style, reset: reset, showDetections: showDetections) }
    static func dismantleUIView(_ view: ReplayComparisonSurface, coordinator: ()) { view.detach() }
}

struct MotionReplayView: View {
    let motion: ReconstructedMotion
    let sourceURL: URL
    let pose: PoseResult
    let retry: () -> Void
    let onReady: (() -> Void)?
    @StateObject private var replay: SynchronizedReplayModel
    @State private var settings = false
    @AppStorage("motionVisualStyle") private var storedStyle = MotionVisualStyle.skeleton.rawValue
    @AppStorage("genuineKinaTraxDisplayV6") private var migratedJointDisplay = false
    @AppStorage("showRecordedDetections") private var showDetections = true
    @Environment(\.scenePhase) private var scenePhase
    private var style: MotionVisualStyle { MotionVisualStyle(rawValue: storedStyle) ?? .skeleton }
    init(motion: ReconstructedMotion, sourceURL: URL, pose: PoseResult, retry: @escaping () -> Void, onReady: (() -> Void)? = nil) {
        self.motion = motion; self.sourceURL = sourceURL; self.pose = pose; self.retry = retry; self.onReady = onReady
        _replay = StateObject(wrappedValue: SynchronizedReplayModel(url: sourceURL, motion: motion, duration: pose.duration,
                                                                  sourceSampleTimes: pose.frames.map(\.time)))
    }
    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text(pose.selectedCaptureMode.hasPrefix("Synthetic") ? "Timing / model test fixture" : (pose.selectedCaptureMode == "Recorded validation video" ? "Recorded validation clip" : "Your swing"))
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.white.opacity(0.8))
                    .accessibilityIdentifier("motionEstimateLabel")
                Spacer()
                Button { replay.pause(); settings = true } label: { Image(systemName: "gearshape").font(.title3).padding(9) }
                    .accessibilityLabel("Replay settings").accessibilityIdentifier("settingsButton")
            }
            ReplayComparison(motion: motion, replay: replay, fixture: pose.selectedCaptureMode.hasPrefix("Synthetic"), pose: pose, showDetections: showDetections, style: style, reset: replay.cameraReset)
            if let error = replay.error { Text(error).font(.caption).foregroundStyle(.orange) }
            HStack(spacing: 12) {
                Button { replay.toggle() } label: { Image(systemName: replay.playing ? "pause.fill" : (replay.time >= replay.duration ? "arrow.counterclockwise" : "play.fill")).frame(width: 30, height: 34) }
                    .accessibilityLabel(replay.playing ? "Pause" : "Play").accessibilityIdentifier("playPause")
                    .accessibilityValue(String(format: "Actual playback rate %.2f", replay.actualRate))
                Text(replay.speed == 0.25 ? "¼×" : replay.speed == 0.5 ? "½×" : "1×").font(.caption.weight(.semibold))
                Slider(value: Binding(get: { replay.time }, set: { replay.seek($0) }), in: 0...max(0.001, replay.duration))
                    .tint(.white).accessibilityLabel("Shared video and 3D position").accessibilityIdentifier("scrubber")
                    .accessibilityValue(String(format: "%.3f of %.3f seconds", replay.time, replay.duration))
                Text(String(format: "%.2f / %.2f", replay.time, replay.duration)).font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.7))
                Button { replay.pause(); retry() } label: { Image(systemName: "plus.viewfinder").font(.title3).frame(width: 34, height: 34) }
                    .accessibilityLabel("Try another swing").accessibilityIdentifier("tryAgain")
            }.padding(.horizontal, 12).padding(.vertical, 4).background(.white.opacity(0.06), in: Capsule())
        }.padding(.horizontal, 16).padding(.vertical, 8).foregroundStyle(.white)
            .background(Color(red: 0.025, green: 0.045, blue: 0.065).ignoresSafeArea())
            .onAppear {
                replay.onReady = onReady
                if !migratedJointDisplay || ProcessInfo.processInfo.arguments.contains("--ui-testing") {
                    storedStyle = MotionVisualStyle.skeleton.rawValue
                    migratedJointDisplay = true
                }
                if ProcessInfo.processInfo.arguments.contains("--ui-testing") { showDetections = true }
                if scenePhase == .active { replay.activate(); UIApplication.shared.isIdleTimerDisabled = true }
            }
            .onDisappear { replay.deactivate(); UIApplication.shared.isIdleTimerDisabled = false }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { replay.activate() } else { replay.deactivate() }
                UIApplication.shared.isIdleTimerDisabled = phase == .active
            }
            .sheet(isPresented: $settings) { replaySettings }
    }
    private var replaySettings: some View {
        NavigationStack {
            Form {
                Section("Playback") {
                    Picker("Speed", selection: Binding(get: { replay.speed }, set: { replay.changeSpeed($0) })) {
                        Text("¼×").tag(0.25); Text("½×").tag(0.5); Text("1×").tag(1.0)
                    }.pickerStyle(.segmented)
                    Picker("3D style", selection: $storedStyle) {
                        ForEach(MotionVisualStyle.allCases, id: \.rawValue) { style in Text(style.rawValue).tag(style.rawValue) }
                    }.pickerStyle(.segmented).accessibilityIdentifier("visualStyle")
                    Toggle("Show 2D detections on video", isOn: $showDetections).accessibilityIdentifier("showDetections")
                    Button("Reset viewpoint") { replay.resetView(); settings = false }.accessibilityIdentifier("resetViewpoint")
                }
                Section("This swing") {
                    LabeledContent("Batting side", value: motion.battingSide == .left ? "Left" : "Right")
                    Text(pose.summary).font(.subheadline.monospacedDigit()).accessibilityIdentifier("clipMetadata")
                    Text(String(format: "Ready in %.2f s · 3D model %.2f s", motion.stopToVisibleSeconds ?? motion.totalProcessingSeconds, motion.inferenceSeconds))
                        .accessibilityIdentifier("processingTime")
                    Text(String(format: "%d reconstructed poses · %.3f s observed timeline", motion.times.count, (motion.times.last ?? 0) - (motion.times.first ?? 0)))
                }
                if let exposure = pose.captureExposure {
                    Section("Recorded exposure") {
                        Text("Target shutter: 1/1000 s · fixed shutter and ISO")
                        Text("Applied: " + exposure.settings.applied.summary)
                        if let first = exposure.samples.first { Text("Recording start: " + first.summary) }
                        if let last = exposure.samples.last { Text("Recording end: " + last.summary) }
                        if exposure.settings.moreLightNeeded || exposure.samples.contains(where: { ExposurePolicy.needsMoreLight(requestedISO: exposure.settings.requestedISO, maximumISO: exposure.settings.maximumISO, reading: $0) }) {
                            Text("Light was limited at the short shutter.").foregroundStyle(.orange)
                        }
                        Text("These are device observations, not measurements attached to each video frame.").font(.caption)
                    }
                }
                Section("Bat tracking") {
                    if let note = pose.batTrackingNote { Text(note) }
                    if let data = motion.bodyBat {
                        Text("\(data.canonicalAvailability.filter { $0.last == true }.count) frames with a detected tip · \(motion.times.count) estimated body and bat poses")
                        Text("Body and bat motion are estimated together from the full clip. The gold line shows the estimated tip path. Missing tip observations can still produce a bat estimate.")
                        Text("The bat follows the predicted knob and tip, including their changing separation. Its thickness is illustrative; axial roll and physical dimensions are not measured.")
                        Text("Model v2 · checkpoint \(data.checkpointStep)")
                    } else if let track = motion.batTrack {
                        Text("\(track.raw.filter { $0.tip != nil && $0.knob != nil }.count) detected frames · \(track.frames.filter { $0.tip != nil }.count) fitted in 3D")
                        Text("The bat model tracks its tip and knob separately from the body. The gold line shows the estimated tip path. Missing or rejected frames are hidden.")
                        Text("Bat depth and length are estimates from a single camera. A short smoothing window reduces jitter after tracking while keeping a fixed bat length.")
                        if !track.frames.contains(where: { $0.tip != nil }) { Text(track.note) }
                    } else { Text(pose.batTrackingNote ?? "No bat track is available for this clip.") }
                }
                Section("Recorded 2D detections") {
                    Text("Body joints are mint, or orange at lower confidence. The bat tip is yellow and the knob is pink. These are raw detector outputs for the visible video frame. Missing, low-confidence or multiple-person observations are hidden.")
                    if motion.bodyBat != nil {
                        Text("The body and available tip observations inform the 3D estimate. A visible detector point may be incorrect, and missing points do not certify or invalidate predicted 3D motion.")
                    } else {
                        Text("For this older recording, the separate 3D bat fit may reject a visible 2D detection.")
                    }
                }
                Section("Estimated reconstruction") {
                    Text("Video and 3D share one clock. Drag the 3D scene to orbit; pinch to zoom. The camera stays level around a fixed body center. Reset viewpoint restores the starting view.")
                    Text("KinaTrax uses the genuine mesh asset and placement rules from the existing renderer. Its motion is still estimated from this video. Joints shows the same 26 predicted centers; mint marks the left side and amber the right. The ground arrow points toward the pitcher.")
                    Text("Arm and leg meshes are aligned to the predicted joint centers. Bone shapes and rotations are display estimates, not measurements.")
                    Text("3D motion is estimated from one camera in normalized body units. The body center and grid are visual references, not measured biomechanics. The 240 Hz model timeline adds no measured camera detail.")
                }
            }.navigationTitle("Replay settings").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { settings = false }.accessibilityIdentifier("settingsDone") } }
        }.presentationDetents([.medium, .large])
    }
}
