import SwiftUI

private extension VPhoneCellularRadio {
    var title: String {
        switch self {
        case .off: VPhoneLocalization.text("No SIM")
        case .wcdma: "3G (WCDMA)"
        case .lte: "LTE"
        case .nrnsa: "5G NSA"
        case .nr: "5G SA"
        }
    }
}

struct VPhoneCellularView: View {
    let control: VPhoneGuestControl
    @State private var configuration = VPhoneCellularConfiguration()
    @State private var stateToken: Int?
    @State private var loaded = false
    @State private var syncing = false
    @State private var error: String?
    @State private var generation = 0

    private func binding<Value>(_ key: WritableKeyPath<VPhoneCellularConfiguration, Value>) -> Binding<Value> {
        Binding(get: { configuration[keyPath: key] }, set: { value in
            save(configuration.changing(key, to: value))
        })
    }

    private func save(_ next: VPhoneCellularConfiguration) {
        guard loaded, stateToken != nil, !syncing, next != configuration else { return }
        generation += 1
        syncing = true
        let request = generation
        Task { await sync(next, request: request) }
    }

    @MainActor private func sync(_ next: VPhoneCellularConfiguration?, request: Int, background: Bool = false) async {
        guard generation == request else { return }
        if !background { syncing = true }
        if !background { error = nil }
        defer { if generation == request { syncing = false } }
        do {
            var params = next?.parameters ?? [:]
            if next != nil { params["expected_state"] = stateToken }
            let result = try await control.call(next == nil ? "cellular.get" : "cellular.set", params: params)
            guard generation == request else { return }
            guard result.bool("provider_running") == true else {
                loaded = false
                error = "Enable the Cellular Services patch and relaunch the guest app."
                return
            }
            guard let token = result.int("state"), let enabled = result.bool("enabled"), let data = result.int("data_line"),
                  let voice = result.int("voice_line"), let a = result.bool("line1_enabled"),
                  let b = result.bool("line2_enabled"), let c1 = result.string("carrier1"), let c2 = result.string("carrier2"),
                  let first = VPhoneCellularRadio(rawValue: result.string("line1") ?? ""),
                  let second = VPhoneCellularRadio(rawValue: result.string("line2") ?? "")
            else { throw VPhoneGuestControl.ControlError.protocolError("Invalid cellular configuration") }
            let value = VPhoneCellularConfiguration(enabled: enabled, first: first, second: second, data: data,
                                              voice: voice, firstOn: a, secondOn: b, carrier1: c1, carrier2: c2)
            guard data == 0 || value.registered.contains(data)
            else { throw VPhoneGuestControl.ControlError.protocolError("Invalid cellular configuration") }
            stateToken = token
            if configuration != value { configuration = value; error = nil }
            loaded = true
        } catch {
            guard generation == request else { return }
            loaded = false
            if next != nil {
                await sync(nil, request: request)
                guard generation == request else { return }
            }
            self.error = String(describing: error)
        }
    }

    private func radio(_ title: String, _ key: WritableKeyPath<VPhoneCellularConfiguration, VPhoneCellularRadio>) -> some View {
        Picker(VPhoneLocalization.text(title), selection: binding(key)) {
            ForEach(VPhoneCellularRadio.allCases, id: \.self) { item in
                Text(verbatim: item.title).tag(item)
            }
        }
    }

    private func line(_ title: String, _ technology: WritableKeyPath<VPhoneCellularConfiguration, VPhoneCellularRadio>,
                      _ power: WritableKeyPath<VPhoneCellularConfiguration, Bool>,
                      _ carrier: WritableKeyPath<VPhoneCellularConfiguration, String>) -> some View {
        Section {
            radio(title, technology)
            if configuration[keyPath: technology] != .off {
                Toggle(VPhoneLocalization.text("Turn On This Line"), isOn: binding(power))
                VPhoneCarrierField(name: binding(carrier))
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Toggle(isOn: binding(\.enabled)) {
                        Text("Enable Simulation", bundle: VPhoneLocalization.bundle)
                    }
                    .toggleStyle(.checkbox)
                    Text("On iOS 27.2, relaunch Settings to show or hide Cellular. Network routing stays unchanged.", bundle: VPhoneLocalization.bundle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                line("Line 1", \.first, \.firstOn, \.carrier1)
                line("Line 2", \.second, \.secondOn, \.carrier2)
                Section {
                    Picker(VPhoneLocalization.text("Default Voice Line"), selection: binding(\.voice)) {
                        if configuration.registered.isEmpty { Text(VPhoneLocalization.text("None")).tag(0) }
                        ForEach(configuration.registered, id: \.self) { index in
                            Text(VPhoneLocalization.text(index == 1 ? "Line 1" : "Line 2")).tag(index)
                        }
                    }
                    .disabled(configuration.registered.count < 2)
                    Picker(VPhoneLocalization.text("Cellular Data"), selection: binding(\.data)) {
                        Text(VPhoneLocalization.text("Off")).tag(0)
                        ForEach(configuration.registered, id: \.self) { index in
                            Text(VPhoneLocalization.text(index == 1 ? "Line 1" : "Line 2")).tag(index)
                        }
                    }
                    .disabled(configuration.registered.isEmpty)
                    Button { save(VPhoneCellularConfiguration(enabled: configuration.enabled)) } label: {
                        Label {
                            Text("Reset", bundle: VPhoneLocalization.bundle)
                        } icon: { Image(systemName: "arrow.counterclockwise") }
                    }
                } header: {
                    Text("Cellular Services", bundle: VPhoneLocalization.bundle)
                }
            }
            .formStyle(.grouped)
            .disabled(!control.isConnected || !loaded || syncing)
            Divider()
            HStack {
                if !control.isConnected {
                    Text("Guest not connected", bundle: VPhoneLocalization.bundle)
                } else if syncing {
                    ProgressView().controlSize(.small)
                    Text("Syncing…", bundle: VPhoneLocalization.bundle)
                } else if let error {
                    Text(VPhoneLocalization.text(error)).foregroundStyle(.orange)
                    Button { Task { await sync(nil, request: generation) } } label: {
                        Text("Retry", bundle: VPhoneLocalization.bundle)
                    }
                } else if loaded {
                    Text("Synced", bundle: VPhoneLocalization.bundle)
                }
                Spacer(minLength: 0)
            }
            .font(.system(.caption, design: .monospaced))
            .padding(8)
            .background(.bar)
        }
        .task(id: control.isConnected) {
            generation += 1
            loaded = false
            stateToken = nil
            syncing = false
            guard control.isConnected else { return }
            await sync(nil, request: generation)
            // Settings can edit the lines while this panel stays open.
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                if loaded, !syncing { await sync(nil, request: generation, background: true) }
            }
        }
    }
}

private struct VPhoneCarrierField: View {
    @Binding var name: String
    @State private var draft = ""
    @FocusState private var editing: Bool

    private func apply() {
        let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty { name = String(value.prefix(32)) }
        draft = name
    }

    var body: some View {
        TextField(VPhoneLocalization.text("Carrier Name"), text: $draft)
            .focused($editing)
            .onSubmit { editing = false }
            .onChange(of: editing) { _, focused in if !focused { apply() } }
            .onChange(of: name, initial: true) { _, value in if !editing { draft = value } }
    }
}
