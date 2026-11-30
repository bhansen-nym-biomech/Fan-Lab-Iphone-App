import SwiftUI
import SceneKit
import MetalKit
import simd

/// Minimal replay renderer, deliberately separate from the shipping video/KinaTrax UI.
/// Uses actual drawable presentation, not scene construction or didRenderScene, as the endpoint.
struct BenchmarkScene: UIViewRepresentable {
    let motion: BenchmarkMotion
    @Binding var time: Double
    @Binding var playing: Bool
    let onPresented: (Double, Double, Double) -> Void

    func makeCoordinator() -> Renderer { Renderer(self) }
    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .depth32Float
        view.clearColor = MTLClearColorMake(0.025, 0.04, 0.06, 1)
        view.preferredFramesPerSecond = 60
        view.isPaused = false
        view.accessibilityIdentifier = "benchmark3DReplay"
        context.coordinator.prepare(view)
        view.delegate = context.coordinator
        return view
    }
    func updateUIView(_ view: MTKView, context: Context) { context.coordinator.parent = self }
    static func dismantleUIView(_ view: MTKView, coordinator: Renderer) { coordinator.invalidated = true; view.isPaused = true; view.delegate = nil }

    final class Renderer: NSObject, MTKViewDelegate {
        var parent: BenchmarkScene
        private let scene = SCNScene()
        private let camera = SCNNode()
        private var renderer: SCNRenderer?
        private var queue: MTLCommandQueue?
        private var joints: [SCNNode] = [], bones: [SCNNode] = []
        private let bat = SCNNode(geometry: SCNCylinder(radius: 0.018, height: 1))
        var invalidated = false
        private var reported = false
        private var lastTick = 0.0
        private var center = SIMD3<Float>(repeating: 0)
        private var radius: Float = 1
        private let edges = [(0,1),(1,2),(2,3),(3,4),(4,5),(3,6),(6,7),(7,8),(8,9),(9,10),
            (3,11),(11,12),(12,13),(13,14),(14,15),(0,16),(16,17),(17,18),(18,19),(19,20),
            (0,21),(21,22),(22,23),(23,24),(24,25)]

        init(_ parent: BenchmarkScene) { self.parent = parent }

        func prepare(_ view: MTKView) {
            guard let device = view.device else { return }
            queue = device.makeCommandQueue()
            renderer = SCNRenderer(device: device, options: nil)
            renderer?.scene = scene
            camera.camera = SCNCamera(); camera.camera?.fieldOfView = 44
            camera.camera?.zNear = 0.01; camera.camera?.zFar = 1000
            scene.rootNode.addChildNode(camera); renderer?.pointOfView = camera
            let ambient = SCNNode(); ambient.light = SCNLight(); ambient.light?.type = .ambient
            ambient.light?.intensity = 600; scene.rootNode.addChildNode(ambient)
            let light = SCNNode(); light.light = SCNLight(); light.light?.type = .omni
            light.light?.intensity = 1100; light.position = SCNVector3(2, 5, 4); scene.rootNode.addChildNode(light)
            var minimum = SIMD3<Float>(repeating: .infinity), maximum = SIMD3<Float>(repeating: -.infinity)
            let positions = parent.motion.positions
            for i in stride(from: 0, to: positions.count, by: 3) {
                let p = point(positions, i)
                minimum = simd_min(minimum, p); maximum = simd_max(maximum, p)
            }
            center = (minimum+maximum)/2
            radius = max(0.2, simd_length(maximum-minimum)/2)
            let ground = SCNNode(geometry: SCNPlane(width: CGFloat(radius*5), height: CGFloat(radius*5)))
            ground.eulerAngles.x = -.pi/2; ground.position = SCNVector3(center.x, minimum.y-0.03, center.z)
            ground.geometry?.firstMaterial?.diffuse.contents = UIColor(white: 0.22, alpha: 1)
            scene.rootNode.addChildNode(ground)
            for _ in 0..<26 {
                let node = SCNNode(geometry: SCNSphere(radius: 0.014))
                node.geometry?.firstMaterial?.diffuse.contents = UIColor.white
                joints.append(node); scene.rootNode.addChildNode(node)
            }
            for _ in edges {
                let node = SCNNode(geometry: SCNCylinder(radius: 0.008, height: 1))
                node.geometry?.firstMaterial?.diffuse.contents = UIColor.systemMint
                bones.append(node); scene.rootNode.addChildNode(node)
            }
            bat.geometry?.firstMaterial?.diffuse.contents = UIColor.systemOrange
            scene.rootNode.addChildNode(bat)
            updatePose(time: 0)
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
            let motion = parent.motion, times = motion.time_seconds
            var low = 0, high = times.count-1
            while high-low > 1 { let mid = (high+low)/2; if times[mid] <= time { low = mid } else { high = mid } }
            let fraction = Float(min(1, max(0, (time-times[low]) / max(1e-8, times[high]-times[low]))))
            let points = (0..<26).map { j -> SIMD3<Float> in
                let a = point(motion.positions, low*78+j*3), b = point(motion.positions, high*78+j*3)
                return a+(b-a)*fraction
            }
            for i in 0..<26 { joints[i].simdPosition = points[i] }
            for (index, edge) in edges.enumerated() { connect(bones[index], points[edge.0], points[edge.1]) }
            func endpoint(_ j: Int) -> SIMD3<Float> {
                let a = point(motion.bat_positions, low*6+j*3), b = point(motion.bat_positions, high*6+j*3)
                return a+(b-a)*fraction
            }
            connect(bat, endpoint(0), endpoint(1))
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
        func draw(in view: MTKView) {
            guard view.window != nil, view.bounds.width > 0, view.bounds.height > 0,
                  UIApplication.shared.applicationState == .active,
                  let renderer, let descriptor = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable, let command = queue?.makeCommandBuffer() else { return }
            let now = CACurrentMediaTime()
            let delta = lastTick == 0 ? 0 : min(0.1, now-lastTick); lastTick = now
            if reported && parent.playing {
                let next = min(parent.motion.time_seconds.last!, parent.time+delta*0.25)
                parent.time = next
                if next >= parent.motion.time_seconds.last! { parent.playing = false }
            }
            updatePose(time: parent.time)
            let aspect = Float(view.bounds.width/view.bounds.height)
            let halfAngle = min(Float(22 * Double.pi/180), atan(tan(Float(22 * Double.pi/180))*aspect))
            let distance = radius/max(0.01,sin(halfAngle))*1.2
            camera.simdPosition = center+simd_normalize(SIMD3<Float>(0.65,0.22,1))*distance
            camera.look(at: SCNVector3(center), up: SCNVector3(0,1,0), localFront: SCNVector3(0,0,-1))
            renderer.render(atTime: now, viewport: CGRect(origin: .zero, size: view.drawableSize), commandBuffer: command, passDescriptor: descriptor)
            if !reported {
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
                        self.parent.onPresented(0, submitTime, callback)
                    }
                }
                #else
                drawable.addPresentedHandler { [weak self] drawable in
                    let presented = drawable.presentedTime, callback = CACurrentMediaTime()
                    DispatchQueue.main.async {
                        guard let self, !self.invalidated else { return }
                        if presented > 0, !self.reported {
                            self.reported = true
                            self.parent.onPresented(presented, submitTime, callback)
                        }
                    }
                }
                #endif
            }
            command.present(drawable); command.commit()
        }
    }
}
