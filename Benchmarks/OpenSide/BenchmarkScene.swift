import SwiftUI
import SceneKit
import MetalKit
import simd

enum ReplayRig: String, CaseIterable {
    case metsMan = "Mets Man"
    case skeleton = "Skeleton"
    case joints = "Joints"
}

/// The first-draw receipt is attached to the Metal drawable containing the selected rig.
struct BenchmarkScene: UIViewRepresentable {
    let motion: BenchmarkMotion
    @Binding var time: Double
    @Binding var playing: Bool
    var rig: ReplayRig = .metsMan
    var resetViewID = 0
    var battingSide = "R"
    let onPresented: (Double, Double, Double, ReplayRig) -> Void

    func makeCoordinator() -> Renderer { Renderer(self) }
    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.colorPixelFormat = .bgra8Unorm_srgb
        view.depthStencilPixelFormat = .depth32Float
        view.clearColor = MTLClearColorMake(0.042, 0.069, 0.10, 1)
        view.preferredFramesPerSecond = 60
        view.isPaused = false
        view.accessibilityIdentifier = "benchmark3DReplay"
        context.coordinator.prepare(view)
        view.delegate = context.coordinator
        return view
    }
    func updateUIView(_ view: MTKView, context: Context) {
        let renderer = context.coordinator
        let reset = renderer.parent.resetViewID != resetViewID
        renderer.parent = self
        if reset { renderer.resetOrbit() }
        renderer.selectRig(rig)
    }
    static func dismantleUIView(_ view: MTKView, coordinator: Renderer) { coordinator.invalidated = true; view.isPaused = true; view.delegate = nil }

    final class Renderer: NSObject, MTKViewDelegate {
        var parent: BenchmarkScene
        private let scene = SCNScene()
        private let camera = SCNNode()
        private var renderer: SCNRenderer?
        private var queue: MTLCommandQueue?
        private var joints: [SCNNode] = [], bones: [SCNNode] = []
        private let wires = SCNNode()
        private let bat = SCNNode()
        private let footlight = SCNNode()
        private var batGeometry: SCNGeometry?
        private var batBlue: SCNMaterial?, batSilver: SCNMaterial?
        private var blueFootlight: UIImage?, silverFootlight: UIImage?
        private var avatar: MetsManRig?
        private var skeleton: KinaTraxDisplay?
        private var attempted = Set<ReplayRig>()
        private var requestedRig: ReplayRig?
        private var actualRig = ReplayRig.joints
        private var yaw: Float = 0, elevation: Float = 0, zoom: Float = 1
        private var previousPoseTime: Double?
        private weak var view: MTKView?
        private let rigNotice = UILabel()
        var invalidated = false
        private var reported = false
        private var lastTick = 0.0
        private var renderTime = 0.0
        private var boundTime = 0.0
        private var lastSliderUpdate = 0.0
        private var cameraDirty = true, needsFrame = true
        private var settlingFrames = 0
        private var center = SIMD3<Float>(repeating: 0)
        private var radius: Float = 1
        private var pivot = SIMD3<Float>(repeating: 0)
        private var homeHalfExtents = SIMD2<Float>(repeating: 1)
        private let homeElevation: Float = 0.20
        private var fittedScale: Float = 1
        private let edges = [(0,1),(1,2),(2,3),(3,4),(4,5),(3,6),(6,7),(7,8),(8,9),(9,10),
            (3,11),(11,12),(12,13),(13,14),(14,15),(0,16),(16,17),(17,18),(18,19),(19,20),
            (0,21),(21,22),(22,23),(23,24),(24,25)]

        init(_ parent: BenchmarkScene) { self.parent = parent }

        func prepare(_ view: MTKView) {
            guard let device = view.device else { return }
            self.view = view
            NotificationCenter.default.addObserver(self, selector: #selector(becameActive),
                name: UIApplication.didBecomeActiveNotification, object: nil)
            rigNotice.translatesAutoresizingMaskIntoConstraints = false
            rigNotice.font = .preferredFont(forTextStyle: .caption1)
            rigNotice.textColor = .white; rigNotice.backgroundColor = .black.withAlphaComponent(0.75)
            rigNotice.isHidden = true; view.addSubview(rigNotice)
            NSLayoutConstraint.activate([
                rigNotice.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
                rigNotice.topAnchor.constraint(equalTo: view.topAnchor, constant: 8)
            ])
            queue = device.makeCommandQueue()
            renderer = SCNRenderer(device: device, options: nil)
            renderer?.scene = scene
            camera.camera = SCNCamera(); camera.camera?.usesOrthographicProjection = true
            camera.camera?.projectionDirection = .vertical
            camera.camera?.zNear = 0.01; camera.camera?.zFar = 1000
            scene.rootNode.addChildNode(camera); renderer?.pointOfView = camera
            scene.background.contents = ReplayStage.backdrop
            ReplayStage.light(scene.rootNode, battingSide: parent.battingSide)
            var minimum = SIMD3<Float>(repeating: .infinity), maximum = SIMD3<Float>(repeating: -.infinity)
            let positions = parent.motion.positions
            for i in stride(from: 0, to: positions.count, by: 3) {
                let p = point(positions, i)
                minimum = simd_min(minimum, p); maximum = simd_max(maximum, p)
            }
            // Locate the support footprint across stance, stride and the finish.
            // Only near-floor ankle/foot points contribute to the stage center.
            var feet: [SIMD3<Float>] = []
            for offset in stride(from: 0, to: positions.count, by: 78) {
                for joint in [19, 20, 24, 25] { feet.append(point(positions, offset+3*joint)) }
            }
            let floorY = feet.map(\.y).min() ?? minimum.y
            let stature = max(0.2, positions[5*3+2] - floorY)
            let planted = feet.filter { $0.y <= floorY+0.11*stature }.map { SIMD2<Float>($0.x, $0.z) }
            var near = SIMD2<Float>(repeating: .infinity), far = SIMD2<Float>(repeating: -.infinity)
            for p in planted { near = simd_min(near,p); far = simd_max(far,p) }
            let base = (near+far)/2
            let reach = planted.reduce(Float(0)) { max($0, simd_distance(base,$1)) }
            let stageRadius = max(stature*0.53, reach+stature*0.13)
            let floorCenter = SIMD3<Float>(base.x, floorY-0.025*stature, base.y)
            for i in stride(from: 0, to: parent.motion.bat_positions.count, by: 3) {
                let p = point(parent.motion.bat_positions, i)
                minimum = simd_min(minimum, p); maximum = simd_max(maximum, p)
            }
            center = (minimum+maximum)/2
            // Fit both endpoints and every joint in the opening camera plane once.
            // Turning around this pivot never reframes the motion underneath a drag.
            let homeDirection = direction(yaw: homeYaw, elevation: homeElevation)
            let right = simd_normalize(simd_cross(SIMD3<Float>(0,1,0), homeDirection))
            let up = simd_cross(homeDirection, right)
            var lo = SIMD2<Float>(repeating: .infinity), hi = SIMD2<Float>(repeating: -.infinity)
            radius = 0.2
            for values in [positions, parent.motion.bat_positions] {
                for i in stride(from: 0, to: values.count, by: 3) {
                    let p = point(values, i) - center
                    radius = max(radius, simd_length(p))
                    let plane = SIMD2<Float>(simd_dot(p,right), simd_dot(p,up))
                    lo = simd_min(lo,plane); hi = simd_max(hi,plane)
                }
            }
            let groundOffset = floorCenter-center
            let projectedBase = SIMD2<Float>(simd_dot(groundOffset,right), simd_dot(groundOffset,up))
            let projectedRadius = stageRadius*SIMD2<Float>(hypot(right.x,right.z), hypot(up.x,up.z))
            lo = simd_min(lo, projectedBase-projectedRadius); hi = simd_max(hi, projectedBase+projectedRadius)
            let middle = (hi+lo)/2
            pivot = center+right*middle.x+up*middle.y
            homeHalfExtents = (hi-lo)/2
            // The texture rim lies at 86% of diameter. Equal world-plane axes give
            // a circular platform from above, with natural foreshortening in replay.
            let stageDiameter = CGFloat(2*stageRadius/0.86)
            footlight.geometry = SCNPlane(width: stageDiameter, height: stageDiameter)
            footlight.eulerAngles.x = -.pi/2
            footlight.simdPosition = floorCenter
            footlight.renderingOrder = -1
            let ground = SCNMaterial()
            ground.lightingModel = .constant; ground.isDoubleSided = true
            ground.writesToDepthBuffer = false; ground.blendMode = .alpha
            blueFootlight = ReplayStage.footlight(blue: true); silverFootlight = ReplayStage.footlight(blue: false)
            footlight.geometry?.materials = [ground]; scene.rootNode.addChildNode(footlight)
            scene.rootNode.addChildNode(wires)
            for _ in 0..<26 {
                let node = SCNNode(geometry: SCNSphere(radius: 0.014))
                node.geometry?.firstMaterial?.diffuse.contents = UIColor.white
                if let material = node.geometry?.firstMaterial { ReplayStage.surface(material, blue: false) }
                joints.append(node); wires.addChildNode(node)
            }
            for _ in edges {
                let node = SCNNode(geometry: SCNCylinder(radius: 0.008, height: 1))
                node.geometry?.firstMaterial?.diffuse.contents = UIColor(white: 0.52, alpha: 1)
                if let material = node.geometry?.firstMaterial { ReplayStage.surface(material, blue: false) }
                bones.append(node); wires.addChildNode(node)
            }
            if let url = Bundle.main.url(forResource: "SkylineBat", withExtension: "scn", subdirectory: "ReplayRigs"),
               let source = try? SCNScene(url: url),
               let mesh = source.rootNode.childNode(withName: "SkylineBat", recursively: true) {
                batGeometry = mesh.geometry
                bat.addChildNode(mesh)
            } else {
                batGeometry = SCNCylinder(radius: 0.015, height: 1)
                bat.addChildNode(SCNNode(geometry: batGeometry))
            }
            let batMaterial = SCNMaterial()
            batMaterial.lightingModel = .physicallyBased; batMaterial.diffuse.contents = UIColor(white: 0.69, alpha: 1)
            batMaterial.roughness.contents = 0.46; batMaterial.metalness.contents = 0.18; batMaterial.isDoubleSided = true
            batBlue = batMaterial.copy() as? SCNMaterial; batSilver = batMaterial
            if let batBlue { ReplayStage.surface(batBlue, blue: true) }
            ReplayStage.surface(batMaterial, blue: false)
            scene.rootNode.addChildNode(bat)
            let pan = UIPanGestureRecognizer(target:self, action:#selector(orbit(_:)))
            pan.minimumNumberOfTouches = 1; pan.maximumNumberOfTouches = 1
            view.addGestureRecognizer(pan)
            view.addGestureRecognizer(UIPinchGestureRecognizer(target:self,action:#selector(magnify(_:))))
            resetOrbit()
            selectRig(parent.rig)
            updatePose(time: 0)
        }

        func selectRig(_ choice: ReplayRig) {
            guard choice != requestedRig else { return }
            SCNTransaction.begin()
            SCNTransaction.disableActions = true
            defer { SCNTransaction.commit() }
            requestedRig = choice
            needsFrame = true
            if attempted.insert(choice).inserted {
                do {
                    switch choice {
                    case .metsMan:
                        let body = try MetsManRig(motion: parent.motion)
                        ReplayStage.colorRig(body.root, blue: true)
                        avatar = body; scene.rootNode.addChildNode(body.root)
                    case .skeleton:
                        let body = try KinaTraxDisplay()
                        ReplayStage.colorRig(body.root, blue: false)
                        skeleton = body; scene.rootNode.addChildNode(body.root)
                    case .joints: break
                    }
                } catch { print("REPLAY_RIG_FALLBACK \(choice.rawValue): \(error)") }
            }
            let resolved: ReplayRig = choice == .metsMan && avatar != nil ? .metsMan :
                (choice == .skeleton && skeleton != nil ? .skeleton : .joints)
            if resolved != actualRig || batGeometry?.firstMaterial !== (resolved == .metsMan ? batBlue : batSilver) {
                previousPoseTime = nil
                if let material = resolved == .metsMan ? batBlue : batSilver { batGeometry?.materials = [material] }
                footlight.geometry?.firstMaterial?.diffuse.contents = resolved == .metsMan ? blueFootlight : silverFootlight
            }
            actualRig = resolved
            avatar?.root.isHidden = resolved != .metsMan
            skeleton?.root.isHidden = resolved != .skeleton
            wires.isHidden = resolved != .joints
            rigNotice.isHidden = choice == resolved
            if choice != resolved { rigNotice.text = "  \(choice.rawValue) unavailable · showing joints  " }
            view?.accessibilityLabel = "\(resolved.rawValue) 3D replay"
            // Make the revealed skin and its actual pose part of one transaction.
            updatePose(time: renderTime)
        }

        func resetOrbit() {
            // X is across the plate and field Y points toward the pitcher.
            // Preserve the real batting side and choose its open side for the camera.
            yaw = homeYaw
            elevation = homeElevation; zoom = 1
            updateFit(view?.drawableSize ?? .zero)
        }
        private var homeYaw: Float { parent.battingSide == "L" ? -.pi/2+0.12 : .pi/2-0.12 }
        private func direction(yaw: Float, elevation: Float) -> SIMD3<Float> {
            SIMD3<Float>(sin(yaw)*cos(elevation),sin(elevation),cos(yaw)*cos(elevation))
        }
        @objc private func orbit(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view, view.bounds.width > 0, view.bounds.height > 0 else { return }
            let movement = gesture.translation(in: view)
            guard movement != .zero else { return }
            yaw -= Float(movement.x / view.bounds.width) * 1.4 * .pi
            elevation = min(1.30,max(0.015,elevation + Float(movement.y/view.bounds.height)*1.8))
            gesture.setTranslation(.zero, in:view)
            cameraDirty = true
        }
        @objc private func magnify(_ gesture: UIPinchGestureRecognizer) {
            zoom = min(5,max(0.45,zoom*Float(gesture.scale)))
            gesture.scale = 1; cameraDirty = true
        }
        private func updateFit(_ size: CGSize) {
            cameraDirty = true
            guard size.height > 0, size.width > 0 else { return }
            let aspect = Float(size.width/size.height)
            let pad = max(radius*0.075, 0.035)
            fittedScale = 1.045*max(homeHalfExtents.y+pad, (homeHalfExtents.x+pad)/aspect)
        }
        private func updateCamera() {
            camera.camera?.orthographicScale = Double(fittedScale/zoom)
            camera.simdPosition = pivot+direction(yaw: yaw,elevation: elevation)*(radius*4.7)
            camera.look(at: SCNVector3(pivot), up: SCNVector3(0,1,0), localFront: SCNVector3(0,0,-1))
            cameraDirty = false
        }
        @objc private func becameActive() {
            lastTick = 0
            needsFrame = true
        }

        private func point(_ values: [Float], _ index: Int) -> SIMD3<Float> {
            // Field Z up, Y toward pitcher; proper rotation used by the app.
            SIMD3(values[index], values[index+2], -values[index+1])
        }
        private func connect(_ node: SCNNode, _ a: SIMD3<Float>, _ b: SIMD3<Float>) {
            let delta = b-a, length = simd_length(delta)
            node.isHidden = length < 0.00001
            guard !node.isHidden else { return }
            node.simdPosition = (a+b)/2
            node.simdScale = SIMD3(1,length,1)
            node.simdOrientation = simd_quatf(from: SIMD3<Float>(0,1,0), to: delta/length)
        }
        private func updatePose(time: Double) {
            guard time != previousPoseTime else { return }
            previousPoseTime = time
            let motion = parent.motion, times = motion.time_seconds
            var low = 0, high = times.count-1
            while high-low > 1 { let mid = (high+low)/2; if times[mid] <= time { low = mid } else { high = mid } }
            let fraction = Float(min(1, max(0, (time-times[low]) / max(1e-8, times[high]-times[low]))))
            let points = (0..<26).map { j -> SIMD3<Float> in
                let a = point(motion.positions, low*78+j*3), b = point(motion.positions, high*78+j*3)
                return a+(b-a)*fraction
            }
            switch actualRig {
            case .metsMan: avatar?.update(points:points,motion:motion,low:low,high:high,fraction:fraction,rightHanded:parent.battingSide == "R")
            case .skeleton: skeleton?.update(points:points,motion:motion,low:low,high:high,fraction:fraction)
            case .joints:
                for i in 0..<26 { joints[i].simdPosition = points[i] }
                for (index, edge) in edges.enumerated() { connect(bones[index],points[edge.0],points[edge.1]) }
            }
            func endpoint(_ j: Int) -> SIMD3<Float> {
                let a = point(motion.bat_positions, low*6+j*3), b = point(motion.bat_positions, high*6+j*3)
                return a+(b-a)*fraction
            }
            let knob = endpoint(0), tip = endpoint(1)
            connect(bat, knob, tip)
            bat.simdScale = SIMD3(repeating: simd_distance(knob,tip))
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { updateFit(size) }
        func draw(in view: MTKView) {
            guard view.window != nil, view.bounds.width > 0, view.bounds.height > 0,
                  UIApplication.shared.applicationState == .active else { lastTick = 0; return }
            let now = CACurrentMediaTime()
            let externalTime = parent.time
            if externalTime != boundTime {
                // An external seek, including the Replay button at the end.
                renderTime = externalTime; boundTime = externalTime; lastTick = 0
            }
            if reported && parent.playing {
                let end = parent.motion.time_seconds.last!
                if lastTick > 0 { renderTime = min(end, renderTime + min(0.25,now-lastTick)*0.25) }
                lastTick = now
                if now-lastSliderUpdate >= 1.0/12 || renderTime >= end {
                    lastSliderUpdate = now; boundTime = renderTime; parent.time = renderTime
                }
                if renderTime >= end { parent.playing = false }
            } else if lastTick > 0 {
                // Preserve the exact displayed frame when the operator pauses.
                lastTick = 0; boundTime = renderTime; parent.time = renderTime
            }
            // SceneKit consumes bone and camera changes across successive renderer
            // evaluations. Drain those frames before parking at a fresh pose.
            let changed = needsFrame || cameraDirty || previousPoseTime != renderTime
            if changed { settlingFrames = 4 }
            guard !reported || settlingFrames > 0,
                  let renderer, let descriptor = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable, let command = queue?.makeCommandBuffer() else { return }
            let snap = changed && (!parent.playing || needsFrame)
            if snap { SCNTransaction.begin(); SCNTransaction.disableActions = true }
            if cameraDirty { updateCamera() }
            updatePose(time: renderTime)
            if snap { SCNTransaction.commit(); SCNTransaction.flush() }
            renderer.render(atTime: now, viewport: CGRect(origin: .zero, size: view.drawableSize), commandBuffer: command, passDescriptor: descriptor)
            if !reported {
                let drawnRig = actualRig
                let submitTime = CACurrentMediaTime()
                #if targetEnvironment(simulator)
                // Simulator's Metal SDK has no drawable presentation API.
                // Completion supports renderer validation only; it is NOT visible-frame latency.
                command.addCompletedHandler { [weak self] command in
                    let callback = CACurrentMediaTime()
                    guard command.status == .completed else { return }
                    DispatchQueue.main.async {
                        guard let self, !self.invalidated, !self.reported else { return }
                        self.reported = true
                        self.parent.onPresented(0, submitTime, callback, drawnRig)
                    }
                }
                #else
                drawable.addPresentedHandler { [weak self] drawable in
                    let presented = drawable.presentedTime, callback = CACurrentMediaTime()
                    DispatchQueue.main.async {
                        guard let self, !self.invalidated else { return }
                        if presented > 0, !self.reported {
                            self.reported = true
                            self.parent.onPresented(presented, submitTime, callback, drawnRig)
                        }
                    }
                }
                #endif
            }
            command.present(drawable); command.commit()
            needsFrame = false
            settlingFrames = max(0, settlingFrames - 1)
        }
    }
}

/// Native version of the single-player stage in the Swing Match replay.
enum ReplayStage {
    static let tag = UIColor(red: 24/255, green: 144/255, blue: 1, alpha: 1)
    static let backdrop: UIImage = {
        if let url = Bundle.main.url(forResource: "ReplayStudio", withExtension: "png"),
           let studio = UIImage(contentsOfFile: url.path) { return studio }
        let size = CGSize(width: 820, height: 500)
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            let ctx = renderer.cgContext
            let colors = [
                UIColor(red: 27/255, green: 85/255, blue: 128/255, alpha: 1).cgColor,
                UIColor(red: 25/255, green: 53/255, blue: 77/255, alpha: 1).cgColor,
                UIColor(red: 17/255, green: 28/255, blue: 41/255, alpha: 1).cgColor,
            ]
            let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: [0, 0.56, 1])!
            ctx.saveGState(); ctx.scaleBy(x: size.width, y: size.height)
            let center = CGPoint(x: 0.52, y: 0.43)
            ctx.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: 0.72, options: [.drawsAfterEndLocation])
            ctx.restoreGState()
            for x in stride(from: 2, to: Int(size.width), by: 5) {
                let edge = pow(abs(2*CGFloat(x)/size.width-1), 1.6)
                ctx.setFillColor(UIColor(red: 131/255, green: 168/255, blue: 197/255, alpha: 0.105*edge).cgColor)
                for y in stride(from: 2, to: Int(size.height), by: 5) {
                    ctx.fillEllipse(in: CGRect(x: CGFloat(x)-0.6, y: CGFloat(y)-0.6, width: 1.2, height: 1.2))
                }
            }
        }
    }()

    static func footlight(blue: Bool) -> UIImage {
        let diameter: CGFloat = 384, center = CGPoint(x: diameter/2, y: diameter/2)
        let color = blue ? tag : UIColor(white: 0.69, alpha: 1)
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = false
        return UIGraphicsImageRenderer(size: CGSize(width: diameter, height: diameter), format: format).image { renderer in
            let ctx = renderer.cgContext
            let outline = CGRect(x: diameter*0.07, y: diameter*0.07, width: diameter*0.86, height: diameter*0.86)
            ctx.setFillColor(color.withAlphaComponent(blue ? 0.055 : 0.038).cgColor)
            ctx.fillEllipse(in: outline)
            let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                colors: [color.withAlphaComponent(blue ? 0.13 : 0.07).cgColor, color.withAlphaComponent(0).cgColor] as CFArray,
                locations: [0, 1])!
            ctx.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: diameter*0.42, options: [])
            ctx.setStrokeColor(color.withAlphaComponent(blue ? 0.26 : 0.19).cgColor)
            ctx.setLineWidth(1.8); ctx.strokeEllipse(in: outline)
            ctx.setStrokeColor(color.withAlphaComponent(blue ? 0.32 : 0.22).cgColor)
            ctx.setLineDash(phase: 0, lengths: [5, 5]); ctx.strokeEllipse(in: outline)
        }
    }

    static func light(_ root: SCNNode, battingSide: String) {
        let ambient = SCNNode(); ambient.light = SCNLight(); ambient.light?.type = .ambient
        ambient.light?.color = UIColor(red: 0.84, green: 0.90, blue: 0.97, alpha: 1)
        ambient.light?.intensity = 420; root.addChildNode(ambient)
        let side: Float = battingSide == "L" ? -1 : 1
        let sources: [(UIColor, CGFloat, SIMD3<Float>)] = [
            (.white, 820, SIMD3(side*4, 6, 3)),
            (UIColor(red: 0.41, green: 0.77, blue: 0.98, alpha: 1), 650, SIMD3(-side*2, 2, -2)),
            (UIColor(red: 1, green: 0.60, blue: 0.35, alpha: 1), 250, SIMD3(-side, 3, 2)),
        ]
        for (tint, intensity, direction) in sources {
            let node = SCNNode(); node.light = SCNLight(); node.light?.type = .directional
            node.light?.color = tint; node.light?.intensity = intensity
            root.addChildNode(node); node.simdPosition = direction; node.look(at: SCNVector3Zero)
        }
    }

    static func colorRig(_ root: SCNNode, blue: Bool) {
        var seen = Set<ObjectIdentifier>()
        root.enumerateChildNodes { node, _ in
            for geometry in [node.geometry, node.skinner?.baseGeometry] {
                for material in geometry?.materials ?? [] where seen.insert(ObjectIdentifier(material)).inserted {
                    surface(material, blue: blue)
                }
            }
        }
    }

    static func surface(_ material: SCNMaterial, blue: Bool) {
        // Tint after lighting to retain the model's diffuse texture, fabric shading
        // and helmet highlights. Both the bat and body use the same transfer.
        let appearance = blue
            ? "float3(0.00913, 0.27889, 1.0) * (0.24 + 1.05 * shade) + float3(0.26, 0.22, 0.08) * smoothstep(0.87, 1.65, shade)"
            : "float3(0.19 + 0.61 * shade)"
        material.shaderModifiers = [.fragment: """
        #pragma body
        float lit = max(0.0, dot(_output.color.rgb, float3(0.2126, 0.7152, 0.0722)));
        float shade = clamp(pow(lit, 0.67), 0.0, 1.6);
        _output.color.rgb = \(appearance);
        """]
    }
}
