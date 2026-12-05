import SwiftUI
import SceneKit
import MetalKit
import simd

/// Seconds measured from the first frame the two time-aligned swings share.
/// Scrubbing to the end lands on the last pose, including when playback is paused.
struct MatchOverlayTimeline: Equatable {
    let duration: Double
    let peakSeconds: Double
    private let speed = 0.70
    private let finishHold = 0.28

    func seconds(after elapsed: Double) -> Double {
        let offset = (max(0, elapsed) * speed).truncatingRemainder(dividingBy: duration + finishHold)
        return min(duration, offset)
    }

    func elapsed(for seconds: Double) -> Double {
        min(duration, max(0, seconds)) / speed
    }

    var loopDuration: Double { (duration + finishHold) / speed }
}

/// The same tracked swing drives every view. The carousel places candidate
/// averages on a wheel. The overlay translates the two swings just once.
struct MatchReelScene: UIViewRepresentable {
    let motion: BenchmarkMotion
    let battingSide: String
    let match: MetsMatchResult
    let phase: MatchReelPhase
    let startTime: CFTimeInterval
    var pausedAt: CFTimeInterval? = nil
    var split = false
    var onReady: () -> Void = {}
    var onError: (String) -> Void = { _ in }
    var onTimeline: (MatchOverlayTimeline) -> Void = { _ in }
    var onStageTap: () -> Void = {}
    var onOrbitStart: () -> Void = {}
    var resetOrbitID = 0
    /// A chosen-player challenge opens directly into comparison with one reference.
    var comparisonReference: MetsMatchPlayer?
    var onFirst3D: ((Double, Double, Double, ReplayRig) -> Void)?
    private var selectedReference: MetsMatchPlayer { comparisonReference ?? match.winner }

    func makeCoordinator() -> Renderer { Renderer(self) }

    final class StageView: UIView {
        let primary: MTKView
        let matched: MTKView
        var split = false {
            didSet {
                guard oldValue != split else { return }
                matched.isHidden = !split
                setNeedsLayout()
            }
        }

        override init(frame: CGRect) {
            let device = MTLCreateSystemDefaultDevice()
            primary = MTKView(frame: .zero, device: device)
            matched = MTKView(frame: .zero, device: device)
            super.init(frame: frame)
            for pane in [primary, matched] {
                pane.colorPixelFormat = .bgra8Unorm_srgb
                pane.depthStencilPixelFormat = .depth32Float
                pane.isUserInteractionEnabled = false
                addSubview(pane)
            }
            primary.preferredFramesPerSecond = 60
            // One display clock submits both panes in the same Metal command buffer.
            matched.isPaused = true
            matched.isHidden = true
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        override func layoutSubviews() {
            super.layoutSubviews()
            if split {
                let panes = bounds.divided(atDistance: bounds.width / 2, from: .minXEdge)
                primary.frame = panes.slice
                matched.frame = panes.remainder
            } else {
                primary.frame = bounds
            }
        }
    }

    func makeUIView(context: Context) -> StageView {
        let view = StageView(frame: .zero)
        view.isAccessibilityElement = true
        view.accessibilityIdentifier = "matchCarouselStage"
        view.accessibilityLabel = "Mets Man swing carousel"
        context.coordinator.prepare(view)
        view.primary.delegate = context.coordinator
        view.matched.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: StageView, context: Context) {
        if resetOrbitID != context.coordinator.parent.resetOrbitID { context.coordinator.resetOrbit() }
        context.coordinator.parent = self
        view.split = phase == .comparison && split
        view.accessibilityCustomActions = phase == .comparison
            ? [UIAccessibilityCustomAction(name: "Toggle playback controls", target: context.coordinator,
                                           selector: #selector(Renderer.activateControls))]
            : nil
        switch phase {
        case .spin: view.accessibilityLabel = "Mets Man swing carousel"
        case .reveal: view.accessibilityLabel = "Matched swing, " + selectedReference.name
        case .comparison: view.accessibilityLabel = split ? "Your swing on the left, " + selectedReference.name + " on the right" : "Your swing overlaid with " + selectedReference.name
        }
    }

    static func dismantleUIView(_ view: StageView, coordinator: Renderer) {
        coordinator.closed = true
        view.primary.isPaused = true
        view.primary.delegate = nil
        view.matched.delegate = nil
    }

    final class Renderer: NSObject, MTKViewDelegate, UIGestureRecognizerDelegate {
        var parent: MatchReelScene
        var closed = false
        private let scene = SCNScene()
        private let camera = SCNNode()
        private let matchedCamera = SCNNode()
        private var gpu: SCNRenderer?
        private var matchedGPU: SCNRenderer?
        private weak var matchedView: MTKView?
        private var splitFrame: (time: CFTimeInterval, command: MTLCommandBuffer)?
        private var queue: MTLCommandQueue?
        private var wheel: [ReelActor] = []
        private var query: ReelActor?
        private var comparison: ReelAlignment?
        private var previousPhase: MatchReelPhase?
        private var previousSplit = false
        private var lastSize = CGSize.zero
        private var worldWidth: Float = 4
        private var announced = false
        private var waitingForFirstFrame = false
        private var reportedPresentation = false
        private var failed = false
        private var wheelBounds = ReelBounds()
        private var yaw: Float = 0
        private var elevation = ReelBounds.homeElevation
        private var zoom: Float = 1
        private var cameraDirty = false

        init(_ parent: MatchReelScene) { self.parent = parent }

        func prepare(_ view: StageView) {
            guard let device = view.primary.device, let queue = device.makeCommandQueue() else {
                fail("This device could not open the 3D swing reel."); return
            }
            self.queue = queue
            gpu = SCNRenderer(device: device, options: nil)
            matchedGPU = SCNRenderer(device: device, options: nil)
            matchedView = view.matched
            scene.background.contents = ReplayStage.backdrop
            ReplayStage.light(scene.rootNode, battingSide: "R")
            for node in scene.rootNode.childNodes where node.light != nil { node.categoryBitMask = 3 }
            camera.camera = SCNCamera()
            camera.camera?.usesOrthographicProjection = true
            camera.camera?.projectionDirection = .vertical
            camera.camera?.zNear = 0.01
            camera.camera?.zFar = 100
            scene.rootNode.addChildNode(camera)
            matchedCamera.camera = camera.camera?.copy() as? SCNCamera
            matchedCamera.camera?.categoryBitMask = 1
            scene.rootNode.addChildNode(matchedCamera)
            gpu?.scene = scene
            gpu?.pointOfView = camera
            matchedGPU?.scene = scene
            matchedGPU?.pointOfView = matchedCamera
            let pan = UIPanGestureRecognizer(target: self, action: #selector(orbit(_:)))
            pan.minimumNumberOfTouches = 1
            pan.maximumNumberOfTouches = 1
            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(magnify(_:)))
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
            tap.require(toFail: pan)
            tap.require(toFail: pinch)
            for gesture in [pan, pinch, tap] {
                gesture.delegate = self
                view.addGestureRecognizer(gesture)
            }

            let match = parent.match, swing = parent.motion, side = parent.battingSide
            let reference = parent.selectedReference
            let candidates = parent.comparisonReference == nil ? match.carousel : []
            // Archive decoding, mesh preparation and the full-swing framing pass
            // finish before the clock starts. Only the three nearest wheel actors draw.
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                do {
                    var seen = Set([reference.id])
                    var lineup = Array(candidates.filter { seen.insert($0.id).inserted }.prefix(4))
                    lineup.append(reference)
                    let actors = try lineup.map { try ReelActor(motion: $0.motion, side: $0.side) }
                    let user = try ReelActor(motion: swing, side: side)
                    guard let last = actors.last else { throw BenchmarkFailure("No Mets match is available.") }
                    for (actor, mask) in [(user, 2), (last, 1)] {
                        actor.root.categoryBitMask = mask
                        actor.root.enumerateChildNodes { node, _ in node.categoryBitMask = mask }
                    }
                    let alignment = try ReelAlignment(query: user, winner: last, winnerPeak: reference.peakTime)
                    var bounds = ReelBounds()
                    for actor in actors {
                        // Normalize scale in the wheel only. The overlay retains
                        // the actual body-normalized dimensions of both swings.
                        let transform = actor.placement(anchor: actor.ground, position: .zero, scale: 1/actor.stature)
                        bounds.include(actor, transform: transform, from: actor.first, through: actor.last)
                    }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, !self.closed else { return }
                        self.wheel = actors
                        self.query = user
                        self.comparison = alignment
                        self.wheelBounds = bounds
                        for actor in actors + [user] { self.scene.rootNode.addChildNode(actor.root) }
                        user.root.isHidden = true
                        self.parent.onTimeline(alignment.timeline)
                    }
                } catch {
                    let message = error.localizedDescription
                    DispatchQueue.main.async { [weak self] in self?.fail(message) }
                }
            }
        }

        private func fail(_ message: String) {
            guard !failed, !closed else { return }
            failed = true
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.closed else { return }
                self.parent.onError(message)
            }
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { lastSize = .zero }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            !closed && announced && parent.phase == .comparison
        }

        func resetOrbit() {
            yaw = 0
            elevation = ReelBounds.homeElevation
            zoom = 1
            cameraDirty = true
        }

        @objc fileprivate func activateControls() -> Bool {
            guard !closed, parent.phase == .comparison else { return false }
            parent.onStageTap()
            return true
        }

        @objc private func tapped(_ gesture: UITapGestureRecognizer) {
            if gesture.state == .ended { _ = activateControls() }
        }

        @objc private func orbit(_ gesture: UIPanGestureRecognizer) {
            if gesture.state == .began { parent.onOrbitStart() }
            guard gesture.state == .changed, let view = gesture.view,
                  view.bounds.width > 0, view.bounds.height > 0 else { return }
            let movement = gesture.translation(in: view)
            gesture.setTranslation(.zero, in: view)
            yaw -= Float(movement.x/view.bounds.width) * 1.4 * .pi
            elevation = min(1.30, max(0.015, elevation + Float(movement.y/view.bounds.height) * 1.8))
            cameraDirty = true
        }

        @objc private func magnify(_ gesture: UIPinchGestureRecognizer) {
            if gesture.state == .began { parent.onOrbitStart() }
            guard gesture.state == .changed else { return }
            zoom = min(5, max(0.45, zoom * Float(gesture.scale)))
            gesture.scale = 1
            cameraDirty = true
        }

        func draw(in view: MTKView) {
            if view === matchedView {
                if let frame = splitFrame, let matchedGPU,
                   let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable {
                    matchedGPU.render(atTime: frame.time, viewport: CGRect(origin: .zero, size: view.drawableSize),
                                      commandBuffer: frame.command, passDescriptor: pass)
                    frame.command.present(drawable)
                }
                return
            }
            guard !closed, !failed, view.window != nil, UIApplication.shared.applicationState == .active,
                  view.drawableSize.height > 0, view.drawableSize.width > 0,
                  let winner = wheel.last, let query, let comparison,
                  let gpu, let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
                  let command = queue?.makeCommandBuffer() else { return }
            let phase = parent.phase
            let elapsed = announced ? max(0, (parent.pausedAt ?? CACurrentMediaTime()) - parent.startTime) : 0
            let phaseChanged = previousPhase != phase
            let isComparison = phase == .comparison
            let split = isComparison && parent.split
            let layoutChanged = previousSplit != split
            if phaseChanged, isComparison { resetOrbit() }
            SCNTransaction.begin()
            SCNTransaction.disableActions = true
            if phaseChanged || layoutChanged || lastSize != view.drawableSize || cameraDirty {
                let bounds = isComparison ? comparison.bounds : wheelBounds
                let aspect = Float(view.drawableSize.width/view.drawableSize.height)
                let height = max(bounds.halfHeight * 1.10, bounds.halfWidth * (isComparison ? 1.15 : 1.08) / aspect)
                let scale = Double(max(height, 0.1) / (isComparison ? zoom : 1))
                camera.camera?.orthographicScale = scale
                camera.camera?.categoryBitMask = split ? 2 : Int.max
                matchedCamera.camera?.orthographicScale = scale
                worldWidth = 2 * height * aspect
                let focus = isComparison ? bounds.pivot : SIMD3<Float>(0, bounds.middle.y/ReelBounds.cameraUp.y, 0)
                let direction = isComparison
                    ? SIMD3<Float>(sin(yaw)*cos(elevation), sin(elevation), cos(yaw)*cos(elevation))
                    : ReelBounds.cameraDirection
                camera.simdPosition = focus + direction * 12
                camera.look(at: SCNVector3(focus), up: SCNVector3(0,1,0), localFront: SCNVector3(0,0,-1))
                matchedCamera.simdTransform = camera.simdTransform
                lastSize = view.drawableSize
                cameraDirty = false
            }
            if phaseChanged || layoutChanged {
                query.root.isHidden = !isComparison
                query.setAppearance(blue: false, ghost: isComparison && !split)
                winner.setAppearance(blue: phase != .spin, ghost: false)
                previousPhase = phase
                previousSplit = split
            }
            if isComparison {
                for actor in wheel { actor.root.isHidden = actor !== winner }
                let clock = comparison.clock(after: elapsed)
                winner.show(time: comparison.winnerPeak + clock, transform: comparison.winnerTransform)
                query.show(time: comparison.queryPeak + clock, transform: comparison.queryTransform)
            } else {
                let end = Float(wheel.count * 4 - 1)
                let p = min(1, max(0, elapsed / 6.10)), left = 1 - p
                let cursor = phase == .spin ? end * Float(1 - 0.7*pow(left,3.4) - 0.3*pow(left,1.45)) : end
                for (index, actor) in wheel.enumerated() {
                    var offset = Float(index) - cursor
                    offset -= Float(wheel.count) * (offset/Float(wheel.count)).rounded()
                    let distance = abs(offset)
                    actor.root.isHidden = distance >= 1.72
                    if actor.root.isHidden { continue }
                    let prominence = max(0, 1-distance)
                    let emphasis = prominence*prominence*(3-2*prominence)
                    let lock = phase == .reveal ? Float(min(1,elapsed/0.28)) : 0
                    let selected = actor === winner && phase == .reveal
                    let scale = (0.64 + 0.36*emphasis) * (selected ? 1+0.045*lock : 1-0.08*lock) / actor.stature
                    let at = SIMD3<Float>(offset*(0.32+0.024*lock)*worldWidth, 0.07*(1-emphasis), -0.26*min(distance,1.5))
                    let transform = actor.placement(anchor: actor.ground, position: at, scale: scale,
                        angle: min(1,max(-1,offset)) * -0.12)
                    let run = selected ? max(0,elapsed - 0.18) : elapsed + 0.61 + 0.23*Double(index)
                    let t = actor.first + min(actor.duration, selected ? run*0.82 : (run*0.82).truncatingRemainder(dividingBy: actor.duration+0.4))
                    actor.show(time:t, transform:transform)
                }
            }
            SCNTransaction.commit()
            if phaseChanged || layoutChanged { SCNTransaction.flush() }
            let renderTime = CACurrentMediaTime()
            gpu.render(atTime:renderTime, viewport:CGRect(origin:.zero,size:view.drawableSize),
                commandBuffer:command, passDescriptor:pass)
            if split, let matchedView {
                splitFrame = (renderTime, command)
                matchedView.draw()
                splitFrame = nil
            }
            if phaseChanged || layoutChanged {
                let label = isComparison ? (split ? "sideBySide" : "overlay") : String(describing: phase)
                let name = parent.selectedReference.name
                let count = wheel.filter { !$0.root.isHidden }.count + (query.root.isHidden ? 0 : 1)
                command.addCompletedHandler { buffer in
                    if buffer.status == .completed { print("REEL_FRAME \(label) winner=\(name) actors=\(count)") }
                }
            }
            if !announced && !waitingForFirstFrame {
                waitingForFirstFrame = true
                command.addCompletedHandler { [weak self] buffer in
                    let valid = buffer.status == .completed
                    DispatchQueue.main.async {
                        guard let self, !self.closed else { return }
                        guard valid else { self.fail("The 3D swing reel could not be rendered."); return }
                        self.announced = true
                        self.parent.onReady()
                    }
                }
            }
            if parent.onFirst3D != nil, !reportedPresentation {
                let submitted = CACurrentMediaTime()
                #if targetEnvironment(simulator)
                command.addCompletedHandler { [weak self] buffer in
                    let callback = CACurrentMediaTime()
                    guard buffer.status == .completed else { return }
                    DispatchQueue.main.async { [weak self] in
                        self?.reportPresentation(0, submitted: submitted, callback: callback)
                    }
                }
                #else
                drawable.addPresentedHandler { [weak self] drawable in
                    let presented = drawable.presentedTime, callback = CACurrentMediaTime()
                    guard presented > 0 else { return }
                    DispatchQueue.main.async { [weak self] in
                        self?.reportPresentation(presented, submitted: submitted, callback: callback)
                    }
                }
                #endif
            }
            command.present(drawable)
            command.commit()
        }

        private func reportPresentation(_ presented: Double, submitted: Double, callback: Double) {
            guard !closed, !reportedPresentation, let report = parent.onFirst3D else { return }
            reportedPresentation = true
            report(presented, submitted, callback, .metsMan)
        }
    }
}

private typealias V3 = SIMD3<Float>
private typealias Transform3D = simd_float4x4

private extension BenchmarkMotion {
    func reelPoint(_ frame: Int, joint: Int) -> V3 {
        let i = frame*78+joint*3
        return V3(positions[i], positions[i+2], -positions[i+1])
    }
    func reelBat(_ frame: Int, endpoint: Int) -> V3 {
        let i = frame*6+endpoint*3
        return V3(bat_positions[i], bat_positions[i+2], -bat_positions[i+1])
    }
    func reelSample(_ t: Double) -> (low: Int, high: Int, fraction: Float) {
        let times = time_seconds
        var left = 0, right = times.count-1
        while right-left > 1 {
            let middle = (right+left)/2
            if times[middle] <= t { left = middle } else { right = middle }
        }
        let fraction = Float(min(1,max(0,(t-times[left])/(times[right]-times[left]))))
        return (left,right,fraction)
    }
}

private func worldPoint(_ transform: Transform3D, _ p: V3) -> V3 {
    let q = transform * SIMD4(p,1)
    return V3(q.x,q.y,q.z)
}

private final class ReelActor {
    let root = SCNNode()
    let motion: BenchmarkMotion
    let side: String
    let ground: V3
    let stature: Float
    let ringRadius: Float
    private let rig: MetsManRig
    private let bat = SCNNode()
    private let ring = SCNNode()
    private let silverRing: UIImage
    private let blueRing: UIImage
    private var materials: [SCNMaterial] = []
    private var isBlue: Bool?
    private var isGhost = false
    private var lastPoseTime: Double?
    var first: Double { motion.time_seconds[0] }
    var last: Double { motion.time_seconds[motion.time_seconds.count-1] }
    var duration: Double { last-first }

    init(motion: BenchmarkMotion, side: String) throws {
        self.motion = motion
        self.side = side
        rig = try MetsManRig(motion:motion)
        var feet: [V3] = []
        feet.reserveCapacity(4*motion.time_seconds.count)
        for frame in motion.time_seconds.indices {
            for j in [19,20,24,25] { feet.append(motion.reelPoint(frame,joint:j)) }
        }
        let low = feet.map(\.y).min()!
        let height = max(0.2,motion.reelPoint(0,joint:5).y - low)
        stature = height
        var lo = SIMD2<Float>(repeating:.infinity), hi = SIMD2<Float>(repeating:-.infinity)
        let support = feet.filter { $0.y <= low+height*0.11 }.map { SIMD2($0.x,$0.z) }
        for p in support { lo = simd_min(lo,p); hi = simd_max(hi,p) }
        let center = (hi+lo)/2
        ringRadius = max(height*0.53,(support.map { simd_distance(center,$0) }.max() ?? 0)+height*0.13)
        ground = V3(center.x, low-0.025*height, center.y)
        root.addChildNode(rig.root)

        guard let url = Bundle.main.url(forResource:"SkylineBat",withExtension:"scn",subdirectory:"ReplayRigs"),
              let mesh = try SCNScene(url:url).rootNode.childNode(withName:"SkylineBat",recursively:true),
              let geom = mesh.geometry else { throw BenchmarkFailure("The original bat mesh is missing from the swing reel.") }
        let wood = SCNMaterial()
        wood.lightingModel = .physicallyBased
        wood.diffuse.contents = UIColor(white:0.69,alpha:1)
        wood.roughness.contents = 0.46; wood.metalness.contents = 0.18
        geom.materials = [wood]
        bat.addChildNode(mesh); root.addChildNode(bat)

        silverRing = ReplayStage.footlight(blue:false)
        blueRing = ReplayStage.footlight(blue:true)
        let diameter = CGFloat(ringRadius*2/0.86)
        ring.geometry = SCNPlane(width:diameter,height:diameter)
        ring.eulerAngles.x = -.pi/2; ring.simdPosition = ground
        let light = SCNMaterial()
        light.lightingModel = .constant; light.isDoubleSided = true; light.writesToDepthBuffer = false
        light.blendMode = .alpha; light.diffuse.contents = silverRing
        ring.geometry?.materials = [light]
        ring.renderingOrder = -1; root.addChildNode(ring)

        var seen = Set<ObjectIdentifier>()
        for subject in [rig.root,bat] {
            subject.enumerateChildNodes { node, _ in
                for g in [node.skinner?.baseGeometry,node.geometry] {
                    for m in g?.materials ?? [] where seen.insert(ObjectIdentifier(m)).inserted {
                        self.materials.append(m)
                    }
                }
            }
        }
        setAppearance(blue:false,ghost:false)
    }

    func setAppearance(blue: Bool, ghost: Bool) {
        guard isBlue != blue || isGhost != ghost else { return }
        isBlue = blue; isGhost = ghost
        for material in materials {
            ReplayStage.surface(material, blue:blue)
            if !blue && !ghost, var fragment = material.shaderModifiers?[.fragment] {
                // The scanning candidates remain gunmetal until a player locks.
                fragment += "\n_output.color.rgb *= 0.45;"
                material.shaderModifiers = [.fragment:fragment]
            }
            material.isDoubleSided = true
            material.transparency = ghost ? 0.57 : 1
            material.blendMode = ghost ? .alpha : .replace
            material.writesToDepthBuffer = !ghost
            material.readsFromDepthBuffer = !ghost
        }
        rig.root.enumerateChildNodes { node, _ in node.renderingOrder = ghost ? 2 : 0 }
        bat.enumerateChildNodes { node, _ in node.renderingOrder = ghost ? 2 : 0 }
        ring.isHidden = ghost
        ring.geometry?.firstMaterial?.diffuse.contents = blue ? blueRing : silverRing
    }

    /// Rotate a real batsman to his open camera side. For an opposite-handed
    /// overlay the reference only is reflected across field X before this rotation.
    func placement(anchor: V3, position: V3, scale: Float, angle: Float = 0,
                   openSide: String? = nil, mirrored: Bool = false) -> Transform3D {
        let sideSign: Float = (openSide ?? side) == "L" ? 1 : -1
        let rotation = simd_quatf(angle:sideSign*(.pi/2-0.12)+angle,axis:V3(0,1,0))
        var transform = Transform3D(rotation)
        transform.columns.0 *= mirrored ? -scale : scale
        transform.columns.1 *= scale
        transform.columns.2 *= scale
        transform.columns.3 = SIMD4(position-worldPoint(transform,anchor),1)
        return transform
    }

    func show(time: Double, transform: Transform3D) {
        let t = min(last,max(first,time))
        if t != lastPoseTime {
            // The retargeter writes calibrated *world* bone transforms. Solve
            // in neutral coordinates before placing the actor on the moving wheel.
            root.simdTransform = matrix_identity_float4x4
            let (a,b,f) = motion.reelSample(t)
            let points = (0..<26).map { j -> V3 in
                let p = motion.reelPoint(a,joint:j)
                return p+(motion.reelPoint(b,joint:j)-p)*f
            }
            rig.update(points:points,motion:motion,low:a,high:b,fraction:f,rightHanded:side == "R")
            let (knob, tip) = motion.sceneBat(low: a, high: b, fraction: f)
            let length = motion.bat.length
            bat.isHidden = length < 0.00001
            if !bat.isHidden {
                bat.simdPosition = (tip+knob)/2
                bat.simdScale = V3(repeating:length)
                bat.simdOrientation = simd_quatf(from:V3(0,1,0),to:(tip-knob)/length)
            }
            lastPoseTime = t
        }
        root.simdTransform = transform
    }

    func rearAnkle(at t: Double) -> V3 {
        let (a,b,f) = motion.reelSample(t)
        let joint = side == "L" ? 19 : 24
        let p = motion.reelPoint(a,joint:joint)
        return p+(motion.reelPoint(b,joint:joint)-p)*f
    }
}

private struct ReelBounds {
    static let homeElevation: Float = 0.20
    static let cameraDirection = V3(0,sin(homeElevation),cos(homeElevation))
    static let cameraUp = V3(0,cos(homeElevation),-sin(homeElevation))
    private var lower = SIMD2<Float>(repeating:.infinity)
    private var upper = SIMD2<Float>(repeating:-.infinity)
    private var nearDepth = -Float.infinity
    private var farDepth = Float.infinity
    var middle: SIMD2<Float> { (upper+lower)/2 }
    var halfWidth: Float { (upper.x-lower.x)/2 }
    var halfHeight: Float { (upper.y-lower.y)/2 }
    var pivot: V3 {
        let depth = (nearDepth + farDepth) / 2
        return V3(middle.x, (middle.y - depth * Self.cameraUp.z) / Self.cameraUp.y, depth)
    }

    mutating func include(_ actor: ReelActor, transform: Transform3D, from: Double, through: Double) {
        func expand(_ p: V3) {
            let q = worldPoint(transform,p)
            let projected = SIMD2(q.x,simd_dot(q,Self.cameraUp))
            lower = simd_min(lower,projected); upper = simd_max(upper,projected)
            nearDepth = max(nearDepth, q.z); farDepth = min(farDepth, q.z)
        }
        let motion = actor.motion
        let a = motion.reelSample(from).low, b = motion.reelSample(through).high
        for frame in a...b {
            for j in 0..<26 { expand(motion.reelPoint(frame,joint:j)) }
            for endpoint in 0..<2 { expand(motion.reelBat(frame,endpoint:endpoint)) }
        }
        for i in 0..<32 {
            let a = Float(i) * .pi / 16
            expand(actor.ground + actor.ringRadius*V3(cos(a),0,sin(a)))
        }
    }
}

private struct ReelAlignment {
    let queryPeak: Double
    let winnerPeak: Double
    let start: Double
    let timeline: MatchOverlayTimeline
    let queryTransform, winnerTransform: Transform3D
    let bounds: ReelBounds

    init(query: ReelActor, winner: ReelActor, winnerPeak: Double) throws {
        let queryPeak = MetsMatchLibrary.peakBatTime(query.motion)
        let start = max(query.first-queryPeak,winner.first-winnerPeak)
        let end = min(query.last-queryPeak,winner.last-winnerPeak)
        guard queryPeak.isFinite, winnerPeak.isFinite, start < end, start <= 0, end >= 0 else {
            throw BenchmarkFailure("These two swings do not share a valid bat-speed timing window.")
        }
        self.queryPeak = queryPeak; self.winnerPeak = winnerPeak
        self.start = start
        timeline = MatchOverlayTimeline(duration: end-start, peakSeconds: -start)
        let q = query.placement(anchor:query.ground,position:.zero,scale:1)
        var w = winner.placement(anchor:winner.ground,position:.zero,scale:1,openSide:query.side,mirrored:winner.side != query.side)
        let delta = worldPoint(q,query.rearAnkle(at:start+queryPeak)) - worldPoint(w,winner.rearAnkle(at:start+winnerPeak))
        w.columns.3 += SIMD4(delta,0)
        queryTransform = q; winnerTransform = w
        var bounds = ReelBounds()
        bounds.include(query,transform:q,from:start+queryPeak,through:end+queryPeak)
        bounds.include(winner,transform:w,from:start+winnerPeak,through:end+winnerPeak)
        self.bounds = bounds
    }

    func clock(after elapsed: Double) -> Double {
        start + timeline.seconds(after: elapsed)
    }
}
