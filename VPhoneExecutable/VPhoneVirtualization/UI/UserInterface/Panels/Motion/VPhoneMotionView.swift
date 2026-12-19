import SwiftUI

enum VPhoneMotionSensor: String {
    case gyroscope, attitude, accelerometer, magnetometer, altimeter

    var identifier: String { rawValue }
    var axes: [String] {
        switch self {
        case .altimeter: ["Pressure", "Pressure Altitude"]
        case .attitude: ["Roll", "Pitch", "Yaw"]
        default: ["X", "Y", "Z"]
        }
    }

    var ranges: [ClosedRange<Double>] {
        if self == .altimeter { return [VPhoneBarometer.range, VPhoneBarometer.heights, 0 ... 0] }
        if self == .attitude { return [-180 ... 180, -90 ... 90, -180 ... 180] }
        let limit = self == .accelerometer ? 16.0 : 1000.0
        return Array(repeating: -limit ... limit, count: 3)
    }

    var units: String {
        switch self {
        case .gyroscope: "rad/s"
        case .attitude: "°"
        case .accelerometer: "g"
        case .magnetometer: "µT"
        case .altimeter: "hPa"
        }
    }

    var step: Double { self == .gyroscope || self == .accelerometer ? 0.1 : 1 }

    var rangeHint: String {
        switch self {
        case .altimeter: "Enter a pressure from 300 to 1100 hPa or its equivalent altitude."
        case .attitude: "Roll and yaw: -180 to 180°. Pitch: -90 to 90°."
        case .accelerometer: "Enter a number from -16 to 16 for each axis."
        default: "Enter a number from -1000 to 1000 for each axis."
        }
    }

    var section: String {
        switch self {
        case .gyroscope: "Angular Velocity"
        case .attitude: "Device Attitude"
        case .accelerometer: "Linear Acceleration"
        case .magnetometer: "Magnetic Field"
        case .altimeter: "Barometer & Altimeter"
        }
    }
}

struct VPhoneMotionView: View {
    let model: VPhoneMotionModel
    let sensor: VPhoneMotionSensor
    let connected: @MainActor () -> Bool
    var attitudeDials: VPhoneAttitudeDialsWindowController? = nil

    var body: some View {
        VPhoneMotionEditor(model: model, sensor: sensor, attitudeDials: attitudeDials)
            .task(id: connected()) {
                if attitudeDials == nil { await model.connectionChanged(connected()) }
            }
    }
}

struct VPhoneMotionEditor: View {
    @Bindable var model: VPhoneMotionModel
    let sensor: VPhoneMotionSensor
    var attitudeDials: VPhoneAttitudeDialsWindowController? = nil

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Toggle(isOn: $model.enabled) {
                        Text("Enable Simulation", bundle: VPhoneLocalization.bundle)
                    }
                    .toggleStyle(.checkbox)
                    .accessibilityIdentifier(sensor.identifier + "-enabled")
                    Text(VPhoneLocalization.text(sensor == .altimeter
                        ? "Enable simulation before opening the app. Relative altitude starts at zero when the app starts updates."
                        : "Changes sync to the guest immediately. Disabling keeps your axis values."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if sensor == .attitude {
                        Text("Angles describe a stationary pose. Zero is face up. Enable simulation before launching the guest app.", bundle: VPhoneLocalization.bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if sensor == .accelerometer {
                        Text("Acceleration adds to gravity in phone axes. Enable Device Attitude to simulate tilt.", bundle: VPhoneLocalization.bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if sensor == .magnetometer {
                        Text("Device Attitude rotates this reference field into phone axes.", bundle: VPhoneLocalization.bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Section {
                    VPhoneMotionAxisRow(sensor: sensor, index: 0, text: $model.xText, value: $model.xValue)
                    VPhoneMotionAxisRow(sensor: sensor, index: 1, text: $model.yText, value: $model.yValue)
                    if sensor != .altimeter {
                        VPhoneMotionAxisRow(sensor: sensor, index: 2, text: $model.zText, value: $model.zValue)
                    }
                    if model.hasInvalidAxes {
                        Text(VPhoneLocalization.text(sensor.rangeHint))
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Button { model.reset() } label: {
                        Label {
                            Text("Reset", bundle: VPhoneLocalization.bundle)
                        } icon: { Image(systemName: "arrow.counterclockwise") }
                    }
                    .accessibilityIdentifier(sensor.identifier + "-reset")
                    .help(Text(VPhoneLocalization.text(sensor == .altimeter ? "Reset to 1013.25 hPa" : "Set all three axes to zero")))
                } header: {
                    Text(VPhoneLocalization.text(sensor.section))
                }
            }
            .formStyle(.grouped)
            .disabled(!model.canEdit)
            if let attitudeDials {
                VPhoneAttitudeDialsToggle(controller: attitudeDials)
                    .padding(12)
            }
            Divider()
            VPhoneMotionSyncStatus(model: model, sensor: sensor)
        }
    }
}

struct VPhoneAttitudeDialsToggle: View {
    @Bindable var controller: VPhoneAttitudeDialsWindowController

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $controller.isShown) {
                Text("Show Attitude Dials", bundle: VPhoneLocalization.bundle)
            }
            .toggleStyle(.checkbox)
            .accessibilityIdentifier("attitude-show-dials")
            Text("Drag or scroll a dial to adjust its angle. Hover to show its rotation axis.", bundle: VPhoneLocalization.bundle)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct VPhoneMotionAxisRow: View {
    let sensor: VPhoneMotionSensor
    let index: Int
    @Binding var text: String
    @Binding var value: Double

    var body: some View {
        HStack(spacing: 8) {
            ZStack(alignment: .leading) {
                if sensor == .altimeter {
                    ForEach(sensor.axes, id: \.self) { label in
                        Text(VPhoneLocalization.text(label)).hidden()
                    }
                }
                Text(VPhoneLocalization.text(sensor.axes[index]))
            }
            .font(.system(.body, design: .monospaced))
            TextField(VPhoneLocalization.text(sensor.axes[index]), text: $text)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                .accessibilityLabel(VPhoneLocalization.text(sensor.axes[index]))
                .accessibilityIdentifier(sensor.identifier + "-axis-" + sensor.axes[index].lowercased())
            Text(verbatim: sensor == .altimeter && index == 1 ? "m" : sensor.units)
                .foregroundStyle(.secondary)
                .frame(minWidth: sensor == .altimeter ? 26 : nil, alignment: .trailing)
            Stepper(VPhoneLocalization.text(sensor.axes[index]), value: $value, in: sensor.ranges[index], step: sensor.step)
                .labelsHidden()
                .accessibilityLabel(VPhoneLocalization.text(sensor.axes[index]))
        }
    }
}

struct VPhoneMotionSyncStatus: View {
    let model: VPhoneMotionModel
    let sensor: VPhoneMotionSensor

    var body: some View {
        HStack(spacing: 8) {
            if !model.isConnected {
                Text("Guest not connected", bundle: VPhoneLocalization.bundle)
            } else if model.isReading || model.isSending {
                ProgressView().controlSize(.small)
                Text("Syncing…", bundle: VPhoneLocalization.bundle)
            } else if let error = model.error {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                Text(VPhoneLocalization.text(error)).textSelection(.enabled)
            } else if model.hasLoaded {
                if model.providerRunning {
                    Text("Synced", bundle: VPhoneLocalization.bundle)
                } else if sensor != .gyroscope {
                    Text("Enable the device attitude patch and relaunch the guest app.", bundle: VPhoneLocalization.bundle)
                } else {
                    Text("Waiting for sensor service…", bundle: VPhoneLocalization.bundle)
                }
            }
            Spacer(minLength: 0)
            if model.canRetry {
                Button { model.retry() } label: { Text("Retry", bundle: VPhoneLocalization.bundle) }
            } else if model.isConnected, !model.hasLoaded, !model.isReading {
                Button { Task { await model.connectionChanged(true) } } label: {
                    Text("Retry", bundle: VPhoneLocalization.bundle)
                }
            }
        }
        .font(.system(.caption, design: .monospaced))
        .padding(8)
        .background(.bar)
    }
}

#Preview {
    let sample = VPhoneMotionReply(
        configuration: VPhoneMotionConfiguration(enabled: true, x: 1.25, y: 0, z: -0.75),
        providerRunning: true,
    )
    let model = VPhoneMotionModel(read: { sample }, write: {
        VPhoneMotionReply(configuration: $0, providerRunning: true)
    })
    return VPhoneMotionView(model: model, sensor: .gyroscope, connected: { true })
        .frame(width: 440, height: 380)
}
