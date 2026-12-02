import SwiftUI

struct SwingCaptureSettingsPanel<Options: View>: View {
    @ObservedObject var model: BenchmarkModel
    @Binding var swingMatchEnabled: Bool
    let onDone: () -> Void
    @ViewBuilder let options: () -> Options
    @State private var reading: CameraExposureReading?

    var body: some View {
        GeometryReader { geometry in
            let bottom = geometry.safeAreaInsets.bottom + 58
            let availableWidth = geometry.size.width - geometry.safeAreaInsets.leading - geometry.safeAreaInsets.trailing - 24
            let width = min(availableWidth, min(410, max(320, geometry.size.width * 0.36)))
            let height = min(355, max(0, geometry.size.height - geometry.safeAreaInsets.top - bottom - 8))
            ZStack(alignment: .bottomTrailing) {
                Color.black.opacity(0.15)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onDone)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 6) {
                        Text("Settings").font(.headline)
                        Spacer()
                        options()
                        Button(action: onDone) {
                            Image(systemName: "xmark").frame(width: 44, height: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Close settings")
                        .accessibilityIdentifier("closeCaptureSettings")
                    }
                    .padding(.leading, 14)
                    Divider().overlay(.white.opacity(0.12))
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            captureControls
                            Divider().overlay(.white.opacity(0.12))
                            exposureControls
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white)
                .frame(width: width, height: height, alignment: .topLeading)
                .background(.black.opacity(0.96), in: RoundedRectangle(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.15)) }
                .shadow(color: .black.opacity(0.45), radius: 12, y: 6)
                .tint(Color(red: 0.23, green: 0.51, blue: 0.96))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("captureSettingsPanel")
                .padding(.trailing, geometry.safeAreaInsets.trailing + 10)
                .padding(.bottom, bottom)
            }
            .accessibilityAddTraits(.isModal)
        }
        .task(id: model.captureVisible) {
            reading = nil
            guard model.captureVisible else { return }
            while !Task.isCancelled {
                let next = await model.capture.exposureReading()
                guard !Task.isCancelled else { return }
                reading = next
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    @ViewBuilder private var captureControls: some View {
        if model.matchingAvailable {
            Toggle("Swing Match", isOn: $swingMatchEnabled)
                .accessibilityIdentifier("swingMatchToggle")
        }
        LabeledContent("Hitter") {
            Picker("Batting side", selection: Binding(get: { model.cameraSide }, set: model.setHitterSide)) {
                Text("Left").tag("L")
                Text("Right").tag("R")
            }
            .pickerStyle(.segmented).frame(maxWidth: 170)
            .accessibilityIdentifier("captureHitterSide")
        }
        LabeledContent("Frames") {
            Picker("Capture frames at 60 fps", selection: Binding(get: { model.frameCount }, set: model.setCaptureFrameCount)) {
                Text("60 · 1 s").tag(60)
                Text("120 · 2 s").tag(120)
            }
            .pickerStyle(.segmented).frame(maxWidth: 170)
            .accessibilityIdentifier("captureFrameCount")
        }
    }

    private var isoChoices: [CameraISO] {
        guard let reading else { return CameraISO.allCases }
        return CameraISO.allCases.filter { iso in
            iso == .automatic || iso == model.cameraExposure.iso ||
                reading.manualISORange?.contains(Float(iso.rawValue)) == true
        }
    }

    @ViewBuilder private var exposureControls: some View {
        let settings = model.cameraExposure
        LabeledContent(settings.usesManualISO ? "Shutter" : "Shutter limit") {
            Picker("Shutter", selection: Binding(get: { settings.shutter },
                set: { model.setCameraExposure(shutter: $0, bias: settings.bias, iso: settings.iso) })) {
                ForEach(CameraShutterLimit.allCases, id: \.self) { shutter in
                    Text(verbatim: shutter == .automatic ? "Auto" : "1/\(shutter.rawValue) s").tag(shutter)
                }
            }
            .pickerStyle(.menu).labelsHidden().accessibilityIdentifier("cameraShutterLimit")
        }
        LabeledContent("ISO") {
            Picker("ISO", selection: Binding(get: { settings.iso },
                set: { model.setCameraExposure(shutter: settings.shutter, bias: settings.bias, iso: $0) })) {
                ForEach(isoChoices, id: \.self) { iso in
                    Text(verbatim: iso == .automatic ? "Auto" : String(iso.rawValue)).tag(iso)
                }
            }
            .pickerStyle(.menu).labelsHidden().accessibilityIdentifier("cameraISO")
            .disabled(settings.shutter == .automatic || isoChoices.count == 1)
        }
        if settings.shutter == .automatic {
            Text("Choose a shutter speed to set ISO manually.").font(.caption).foregroundStyle(.secondary)
        }
        if !settings.usesManualISO {
            LabeledContent("Brightness (EV)") {
                Picker("Brightness (EV)", selection: Binding(get: { settings.bias },
                    set: { model.setCameraExposure(shutter: settings.shutter, bias: $0, iso: settings.iso) })) {
                    ForEach(cameraBrightnessChoices, id: \.self) { bias in
                        Text(bias.formatted(.number.precision(.fractionLength(0...1)))).tag(bias)
                    }
                }
                .pickerStyle(.segmented).frame(maxWidth: 170)
                .accessibilityIdentifier("cameraExposureBias")
            }
        }
        Group {
            if let reading {
                Text("Live · 1/\(1 / reading.exposureSeconds, specifier: "%.0f") s · ISO \(reading.iso, specifier: "%.0f")")
                    .monospacedDigit().accessibilityIdentifier("cameraExposureReading")
                if settings.usesManualISO && reading.manualISORange == nil {
                    Text("Manual ISO is unavailable on this camera.")
                } else if !reading.continuousAutoExposure && !reading.manualExposure {
                    Text("This camera is using its default exposure.")
                } else if !settings.usesManualISO, settings.shutter != .automatic, let limit = reading.effectiveMaxSeconds,
                          abs(limit * Double(settings.shutter.rawValue) - 1) > 0.02 {
                    Text("Supported limit · 1/\(1 / limit, specifier: "%.0f") s").monospacedDigit()
                }
            } else if model.inputMode == .camera {
                Text(model.captureVisible ? "Metering…" : "Start the camera preview to see shutter and ISO.")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}
