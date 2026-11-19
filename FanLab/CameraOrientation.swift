import SwiftUI
import CoreMotion

// Physical phone orientation, deliberately independent of UIInterfaceOrientation.
enum PhoneOrientation: String, Codable, CaseIterable {
    case portrait, portraitUpsideDown, landscapeLeft, landscapeRight
    // Rear wide camera on the supported iPhone: native sensor is landscapeLeft.
    var captureDegrees: Double {
        switch self {
        case .portrait: return 90
        case .portraitUpsideDown: return 270
        case .landscapeLeft: return 0
        case .landscapeRight: return 180
        }
    }
    var canvasDegrees: Double { 90 - captureDegrees }
    static func from(device: UIDeviceOrientation) -> Self? {
        switch device {
        case .portrait: return .portrait
        case .portraitUpsideDown: return .portraitUpsideDown
        case .landscapeLeft: return .landscapeLeft
        case .landscapeRight: return .landscapeRight
        default: return nil
        }
    }
    static func from(interface: UIInterfaceOrientation) -> Self? {
        switch interface {
        case .portrait: return .portrait
        case .portraitUpsideDown: return .portraitUpsideDown
        case .landscapeLeft: return .landscapeRight
        case .landscapeRight: return .landscapeLeft
        default: return nil
        }
    }
}

struct CameraOrientationSnapshot: Codable, Sendable {
    let interfaceOrientation: String
    let physicalOrientation: String
    let rotationDegrees: Double
    var canvasRotationDegrees: Double = 0
    var source: String = "gravity"
    var previewRotationDegrees: Double? = nil
}

enum CameraOrientationPolicy {
    // A dead band prevents alternating orientations near a diagonal.
    // When the phone lies flat, keep the last well-defined orientation.
    static func resolveGravity(x: Double, y: Double, previous: PhoneOrientation?) -> PhoneOrientation? {
        guard x.isFinite, y.isFinite else { return previous }
        if abs(x) > 0.65, abs(x) > abs(y) + 0.12 { return x < 0 ? .landscapeLeft : .landscapeRight }
        if abs(y) > 0.65, abs(y) > abs(x) + 0.12 { return y < 0 ? .portrait : .portraitUpsideDown }
        return previous
    }
    static func compensation(physical: PhoneOrientation, interface: UIInterfaceOrientation) -> Double? {
        guard let scene = PhoneOrientation.from(interface: interface) else { return nil }
        let degrees = (physical.canvasDegrees - scene.canvasDegrees).truncatingRemainder(dividingBy: 360)
        return degrees > 180 ? degrees - 360 : degrees < -180 ? degrees + 360 : degrees
    }
    static func canvasSize(in bounds: CGSize, compensation: Double) -> CGSize {
        abs(compensation.truncatingRemainder(dividingBy: 180)) == 90
            ? CGSize(width: bounds.height, height: bounds.width) : bounds
    }
    static func snapshot(interface: UIInterfaceOrientation, physical: PhoneOrientation, source: String) -> CameraOrientationSnapshot? {
        guard let compensation = compensation(physical: physical, interface: interface),
              let scene = PhoneOrientation.from(interface: interface) else { return nil }
        let interfaceName = scene == .landscapeLeft ? "landscapeRight" : scene == .landscapeRight ? "landscapeLeft" : scene.rawValue
        return .init(interfaceOrientation: interfaceName, physicalOrientation: physical.rawValue,
                     rotationDegrees: physical.captureDegrees, canvasRotationDegrees: compensation, source: source)
    }
}

@MainActor
final class PhoneOrientationModel: ObservableObject {
    @Published private(set) var physical: PhoneOrientation?
    private let motion = CMMotionManager()
    private var timer: Timer?
    private var lastSampleTime: TimeInterval?
    private let fixture = ProcessInfo.processInfo.arguments.contains("--ui-testing")
    private var fixtureObserver: NSObjectProtocol?
    func start() {
        guard timer == nil, fixtureObserver == nil else { return }
        if fixture {
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            updateFixture()
            fixtureObserver = NotificationCenter.default.addObserver(forName: UIDevice.orientationDidChangeNotification,
                object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.updateFixture() }
                }
            return
        }
        guard motion.isDeviceMotionAvailable else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 20
        motion.startDeviceMotionUpdates()
        let timer = Timer(timeInterval: 1.0 / 20, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sampleGravity() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }
    func stop() {
        timer?.invalidate(); timer = nil
        motion.stopDeviceMotionUpdates(); lastSampleTime = nil
        if let fixtureObserver {
            NotificationCenter.default.removeObserver(fixtureObserver)
            self.fixtureObserver = nil
            UIDevice.current.endGeneratingDeviceOrientationNotifications()
        }
    }
    private func sampleGravity() {
        guard let sample = motion.deviceMotion else { return }
        lastSampleTime = sample.timestamp
        let resolved = CameraOrientationPolicy.resolveGravity(x: sample.gravity.x, y: sample.gravity.y, previous: physical)
        if physical != resolved { physical = resolved }
    }
    private func updateFixture() {
        let args = ProcessInfo.processInfo.arguments
        let resolved: PhoneOrientation?
        if args.contains("--fixture-gravity-left") {
            resolved = CameraOrientationPolicy.resolveGravity(x: -1, y: 0, previous: nil)
        } else if args.contains("--fixture-gravity-right") {
            resolved = CameraOrientationPolicy.resolveGravity(x: 1, y: 0, previous: nil)
        } else { resolved = PhoneOrientation.from(device: UIDevice.current.orientation) ?? physical }
        if physical != resolved { physical = resolved }
    }
    func snapshot(interface: UIInterfaceOrientation) -> CameraOrientationSnapshot? {
        // Sample again at Start; a stale portrait UI cannot select movie orientation.
        if fixture { updateFixture() } else { sampleGravity() }
        guard let physical, fixture || lastSampleTime.map({ ProcessInfo.processInfo.systemUptime - $0 < 1 }) == true else { return nil }
        return CameraOrientationPolicy.snapshot(interface: interface, physical: physical, source: fixture ? "test fixture" : "gravity")
    }
}

// Camera, player and skeleton share this coordinate space. If UIKit's scene
// has not rotated, rotate and resize the whole canvas to match the actual phone.
struct OrientationCanvas<Content: View>: UIViewControllerRepresentable {
    @ObservedObject var orientation: PhoneOrientationModel
    let content: Content
    init(orientation: PhoneOrientationModel, @ViewBuilder content: () -> Content) {
        self.orientation = orientation; self.content = content()
    }
    func makeUIViewController(context: Context) -> OrientationCanvasController<Content> {
        OrientationCanvasController(rootView: content, physical: orientation.physical)
    }
    func updateUIViewController(_ controller: OrientationCanvasController<Content>, context: Context) {
        controller.host.rootView = content
        controller.physical = orientation.physical
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
    }
}

final class OrientationCanvasController<Content: View>: UIViewController {
    let host: UIHostingController<Content>
    var physical: PhoneOrientation?
    init(rootView: Content, physical: PhoneOrientation?) {
        host = UIHostingController(rootView: rootView); self.physical = physical
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        addChild(host); view.addSubview(host.view); host.didMove(toParent: self)
        host.view.backgroundColor = .black
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let scene = view.window?.windowScene?.interfaceOrientation ?? .unknown
        let degrees = physical.flatMap { CameraOrientationPolicy.compensation(physical: $0, interface: scene) } ?? 0
        let size = CameraOrientationPolicy.canvasSize(in: view.bounds.size, compensation: degrees)
        UIView.performWithoutAnimation {
            host.view.bounds = CGRect(origin: .zero, size: size)
            host.view.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
            host.view.transform = CGAffineTransform(rotationAngle: degrees * .pi / 180)
        }
    }
    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { [weak self] _ in self?.view.setNeedsLayout() }) { [weak self] _ in
            self?.view.setNeedsLayout(); self?.view.layoutIfNeeded()
        }
    }
}
