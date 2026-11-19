import SwiftUI
import AVFoundation

@main
struct FanLabApp: App {
    @UIApplicationDelegateAdaptor(FanLabAppDelegate.self) private var delegate
    @StateObject private var orientation = PhoneOrientationModel()
    @Environment(\.scenePhase) private var scenePhase
    var body: some Scene {
        WindowGroup {
            OrientationCanvas(orientation: orientation) { ContentView().environmentObject(orientation) }
                .ignoresSafeArea().preferredColorScheme(.dark)
                .onAppear { orientation.start() }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { orientation.start() } else if phase == .background { orientation.stop() }
                }
        }
    }
}

// The portrait-only restriction is an explicit simulator fixture, never a normal launch policy.
final class FanLabAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        let args = ProcessInfo.processInfo.arguments
        return args.contains("--ui-testing") && args.contains("--fixture-portrait-interface")
            ? .portrait : [.portrait, .landscapeLeft, .landscapeRight]
    }
}

struct PrimaryButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.headline).frame(maxWidth: .infinity).padding(.vertical, 16)
            .foregroundStyle(.black).background(.mint.opacity(configuration.isPressed ? 0.65 : 1), in: RoundedRectangle(cornerRadius: 16))
    }
}

final class PreviewSurface: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    var testing = false
    var device: AVCaptureDevice?
    weak var orientation: PhoneOrientationModel?
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var previewObservation: NSKeyValueObservation?
    private var captureObservation: NSKeyValueObservation?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // Recreate only after attachment, when the real layer transform is known.
        resetCoordinator()
        applyOrientation()
    }
    override func layoutSubviews() { super.layoutSubviews(); applyOrientation() }
    private func resetCoordinator() {
        previewObservation?.invalidate(); previewObservation = nil
        captureObservation?.invalidate(); captureObservation = nil
        rotation = nil
    }
    private func configureCoordinatorIfNeeded() {
        guard window != nil, let device else { return }
        if rotation?.device === device { return }
        resetCoordinator()
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: preview)
        rotation = coordinator
        // Apple delivers both observations on main. Apply synchronously so a
        // queued stale angle cannot overwrite the layer after a rotation.
        previewObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { [weak self] coordinator, _ in
            MainActor.assumeIsolated { self?.applyPreviewAngle(coordinator.videoRotationAngleForHorizonLevelPreview) }
        }
        captureObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) { _, _ in
            // Retain observation so capture follows physical orientation, including
            // when interface rotation is delayed or restricted. Read it at Start.
        }
        applyPreviewAngle(coordinator.videoRotationAngleForHorizonLevelPreview)
    }
    private func applyPreviewAngle(_ angle: Double) {
        guard angle.isFinite, let connection = preview.connection, connection.isVideoRotationAngleSupported(angle) else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if abs(connection.videoRotationAngle - angle) > 0.001 { connection.videoRotationAngle = angle }
        if connection.isVideoMirroringSupported { connection.automaticallyAdjustsVideoMirroring = false; connection.isVideoMirrored = false }
        CATransaction.commit()
    }
    func applyOrientation() {
        guard window != nil else { return }
        configureCoordinatorIfNeeded()
        if let rotation { applyPreviewAngle(rotation.videoRotationAngleForHorizonLevelPreview) }
        if testing, let state = diagnosticSnapshot() {
            isAccessibilityElement = true
            accessibilityIdentifier = "cameraOrientation"
            accessibilityValue = "\(state.interfaceOrientation):\(Int(state.rotationDegrees)):\(Int(state.canvasRotationDegrees))"
        }
    }
    private func diagnosticSnapshot() -> CameraOrientationSnapshot? {
        guard let scene = window?.windowScene?.interfaceOrientation else { return nil }
        return orientation?.snapshot(interface: scene)
    }
    func captureSnapshot() -> CameraOrientationSnapshot? {
        applyOrientation()
        guard var state = diagnosticSnapshot() else { return nil }
        if testing { return state }
        guard let rotation, let connection = preview.connection else { return nil }
        let previewAngle = rotation.videoRotationAngleForHorizonLevelPreview
        guard connection.isVideoRotationAngleSupported(previewAngle) else { return nil }
        applyPreviewAngle(previewAngle)
        // The movie angle is deliberately NOT copied from the preview angle.
        state = CameraOrientationSnapshot(interfaceOrientation: state.interfaceOrientation,
            physicalOrientation: state.physicalOrientation,
            rotationDegrees: rotation.videoRotationAngleForHorizonLevelCapture,
            canvasRotationDegrees: state.canvasRotationDegrees, source: "rotation coordinator; gravity canvas",
            previewRotationDegrees: previewAngle)
        return state
    }
}
final class PreviewViewController: UIViewController {
    let surface = PreviewSurface()
    override func loadView() { view = surface }
    override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); surface.applyOrientation() }
    override func viewDidLayoutSubviews() { super.viewDidLayoutSubviews(); surface.applyOrientation() }
    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in self?.surface.applyOrientation() }
    }
}
struct CameraPreview: UIViewControllerRepresentable {
    let session: AVCaptureSession?
    let device: AVCaptureDevice?
    let orientation: PhoneOrientationModel
    let registerOrientation: (@escaping () -> CameraOrientationSnapshot?) -> Void
    func makeUIViewController(context: Context) -> PreviewViewController {
        let controller = PreviewViewController()
        let view = controller.surface
        view.preview.session = session; view.preview.videoGravity = .resizeAspect
        view.testing = session == nil; view.device = device; view.orientation = orientation
        registerOrientation { [weak view] in view?.captureSnapshot() }
        return controller
    }
    func updateUIViewController(_ controller: PreviewViewController, context: Context) {
        controller.surface.device = device; controller.surface.orientation = orientation
        controller.surface.applyOrientation()
    }
}

struct ContentView: View {
    @StateObject private var model = SessionModel()
    @EnvironmentObject private var orientation: PhoneOrientationModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var settings = false
    @State private var showFallbackVideo = false
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if model.phase == .replay, let result = model.result, let clip = model.clip {
                if let motion = model.motion {
                    MotionReplayView(motion: motion, sourceURL: clip, pose: result, retry: model.retry, onReady: model.motionBecameVisible).id(clip)
                } else if showFallbackVideo {
                    ReplayView(url: clip, result: result, warning: model.message, retry: model.retry).id(clip)
                } else {
                    VStack(spacing: 20) {
                        Text("3D reconstruction unavailable").font(.title2.bold())
                        Text(model.message.replacingOccurrences(of: "3D unavailable. ", with: ""))
                            .multilineTextAlignment(.center).frame(maxWidth: 440)
                        HStack {
                            Button("Try again", action: model.retry).buttonStyle(.borderedProminent)
                            Button("View saved original") { showFallbackVideo = true }.buttonStyle(.bordered)
                        }
                    }.padding(24)
                }
            } else {
                cameraCanvas
            }
        }.task { if NSClassFromString("XCTestCase") == nil { model.prepare() } }
            .onChange(of: scenePhase) { _, phase in if phase == .background { model.backgrounded() } }
            .onChange(of: model.clip) { _, _ in showFallbackVideo = false }
            .sheet(isPresented: $settings) { cameraSettings }
    }
    private var cameraCanvas: some View {
        ZStack {
            if ProcessInfo.processInfo.arguments.contains("--ui-testing") {
                CameraPreview(session: nil, device: nil, orientation: orientation) { model.orientationProvider = $0 }.ignoresSafeArea()
                VStack(spacing: 18) {
                    Text("↑ UP").font(.largeTitle.bold()).foregroundStyle(.mint)
                    HStack { Text("LEFT"); Spacer(); Text("RIGHT") }.padding(.horizontal, 60)
                    Text("CAMERA TEST FIXTURE").font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            } else {
                CameraPreview(session: model.camera.session, device: model.cameraDevice, orientation: orientation) { model.orientationProvider = $0 }.ignoresSafeArea()
            }
            switch model.phase {
            case .counting(let number):
                Text("\(number)").font(.system(size: 100, weight: .bold, design: .rounded))
                    .shadow(color: .black, radius: 10).accessibilityIdentifier("countdownNumber")
            case .recording:
                VStack {
                    Text("Swing").font(.title2.bold()).padding(.horizontal, 20).padding(.vertical, 10)
                        .background(.red.opacity(0.9), in: Capsule()).accessibilityIdentifier("recordingCue")
                    Spacer()
                }.padding(.top, 12)
            case .processing:
                VStack(spacing: 12) {
                    ProgressView().tint(.white)
                    Text("Reconstructing your swing").font(.subheadline)
                }.padding(24).background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 20))
            case .loading, .starting:
                ProgressView().tint(.white)
            case .failed:
                VStack(spacing: 18) {
                    Text(model.message).font(.body).multilineTextAlignment(.center).frame(maxWidth: 360)
                    Button("Try again", action: model.retry).buttonStyle(PrimaryButton()).frame(width: 180).accessibilityIdentifier("retryButton")
                    if AVCaptureDevice.authorizationStatus(for: .video) == .denied {
                        Button("Open camera settings") { if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) } }
                    }
                }.padding(24).background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 20))
            default: EmptyView()
            }
            if model.moreLightNeeded, case .counting = model.phase {
                VStack {
                    Spacer()
                    Text("More light needed · keeping 1/1000 s")
                        .font(.caption.weight(.semibold)).foregroundStyle(.orange)
                        .padding(10).background(.black.opacity(0.7), in: Capsule())
                }.padding(.bottom, 18)
            }
            if model.phase == .ready {
                VStack {
                    HStack {
                        Text("FAN LAB").font(.system(size: 16, weight: .black, design: .rounded)).tracking(1.5)
                            .padding(10).background(.black.opacity(0.35), in: Capsule())
                        Spacer()
                        Button { settings = true } label: { Image(systemName: "gearshape").font(.title3).padding(12) }
                            .background(.black.opacity(0.5), in: Circle()).accessibilityLabel("Settings").accessibilityIdentifier("settingsButton")
                    }
                    Spacer()
                    VStack(spacing: 10) {
                        Text("Full body in view · Steady phone · Good light").font(.caption).shadow(color: .black, radius: 4)
                        if let exposure = model.exposureReading {
                            Text(exposure.summary).font(.caption.monospacedDigit()).accessibilityIdentifier("exposureStatus")
                            if model.moreLightNeeded { Text("More light needed").font(.caption.weight(.semibold)).foregroundStyle(.orange) }
                        }
                        if let side = model.battingSide {
                            Text("Batting \(side.label.lowercased())").font(.caption.weight(.semibold)).accessibilityIdentifier("battingSideLabel")
                            Button("Start", action: model.start).font(.headline).foregroundStyle(.black)
                                .frame(width: 150, height: 52).background(.mint, in: Capsule()).accessibilityIdentifier("startButton")
                        } else {
                            Text("Which side are you batting this swing?").font(.subheadline.weight(.semibold))
                            sideChoices
                        }
                    }.padding(12).background(.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 24))
                }.padding(16)
            }
        }.foregroundStyle(.white)
    }
    private var sideChoices: some View {
        HStack {
            ForEach(BattingSide.allCases, id: \.self) { side in
                Button(side.label) { model.battingSide = side }
                    .buttonStyle(.borderedProminent).tint(model.battingSide == side ? .mint : .gray)
                    .accessibilityIdentifier("battingSide" + side.rawValue)
            }
        }
    }
    private var cameraSettings: some View {
        NavigationStack {
            Form {
                Section("Batting side for this swing") {
                    sideChoices
                    Text("Switch hitters: choose the side you will use before each swing.")
                }
                Section("Your swing") {
                    Text("Frame one person’s full body with room around their swing. Keep the phone steady and use good light.")
                    Text("Tap Start. After one, two, three, swing when you see the cue. The estimated 3D replay starts automatically at ¼×.")
                }
                Section("Camera") {
                    Text(model.mode).accessibilityIdentifier("cameraMode")
                    Text("Sports shutter: 1/1000 second during recording. Exposure is metered before the countdown, then shutter and ISO stay fixed.")
                    if let exposure = model.exposureReading { Text(exposure.summary).font(.subheadline.monospacedDigit()) }
                    if model.moreLightNeeded { Text("More light needed. The shutter stays short, so a dark scene may remain underexposed or noisy.").foregroundStyle(.orange) }
                }
                Section("On this iPhone") {
                    Text("Original full-resolution video is saved locally. Pose analysis stays on this device.")
                    Text("Vision finds body joints; the supplied motion model estimates 3D. Body size is normalized, not measured in meters. The separate bat model detects tip and knob. These estimates do not provide validated biomechanics.")
                }
            }.navigationTitle("Fan Lab").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { settings = false }.accessibilityIdentifier("settingsDone") } }
        }.presentationDetents([.medium, .large])
    }
}
