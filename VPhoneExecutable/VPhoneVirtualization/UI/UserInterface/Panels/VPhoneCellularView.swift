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
    @State private var draftCarrier1 = VPhoneCellularConfiguration.defaultCarrier1
    @State private var draftCarrier2 = VPhoneCellularConfiguration.defaultCarrier2
    @FocusState private var editingCarrier1: Bool
    @FocusState private var editingCarrier2: Bool
    @State private var inFlightConfiguration: VPhoneCellularConfiguration?
    @State private var pendingConfiguration: VPhoneCellularConfiguration?

    private var currentConfiguration: VPhoneCellularConfiguration {
        pendingConfiguration ?? inFlightConfiguration ?? configuration
    }

    private func flushingDrafts(into base: VPhoneCellularConfiguration) -> VPhoneCellularConfiguration {
        var next = base
        let c1 = VPhoneCellularConfiguration.sanitizedCarrierName(
            draftCarrier1,
            fallback: base.carrier1.isEmpty ? VPhoneCellularConfiguration.defaultCarrier1 : base.carrier1
        )
        let c2 = VPhoneCellularConfiguration.sanitizedCarrierName(
            draftCarrier2,
            fallback: base.carrier2.isEmpty ? VPhoneCellularConfiguration.defaultCarrier2 : base.carrier2
        )
        if !editingCarrier1 { draftCarrier1 = c1 }
        if !editingCarrier2 { draftCarrier2 = c2 }
        next.carrier1 = c1
        next.carrier2 = c2
        return next
    }

    private func commitCarriers() {
        save(flushingDrafts(into: currentConfiguration))
    }

    private func binding<Value>(_ key: WritableKeyPath<VPhoneCellularConfiguration, Value>) -> Binding<Value> {
        Binding(get: { currentConfiguration[keyPath: key] }, set: { value in
            save(flushingDrafts(into: currentConfiguration).changing(key, to: value))
        })
    }

    private func save(_ next: VPhoneCellularConfiguration) {
        guard loaded, stateToken != nil, next != currentConfiguration else { return }
        if syncing {
            pendingConfiguration = next
            return
        }
        generation += 1
        syncing = true
        inFlightConfiguration = next
        let request = generation
        Task { await sync(next, request: request) }
    }

    @MainActor private func sync(_ next: VPhoneCellularConfiguration?, request: Int, background: Bool = false) async {
        guard generation == request else { return }
        if !background {
            syncing = true
            error = nil
        }
        var currentNext = next
        while true {
            guard generation == request else { return }
            do {
                var params = currentNext?.parameters ?? [:]
                if currentNext != nil { params["expected_state"] = stateToken }
                let result = try await control.call(currentNext == nil ? "cellular.get" : "cellular.set", params: params)
                guard generation == request else { return }
                guard result.bool("provider_running") == true else {
                    loaded = false
                    inFlightConfiguration = nil
                    pendingConfiguration = nil
                    if !background { syncing = false }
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
                if configuration != value {
                    configuration = value
                    error = nil
                }
                loaded = true
                if !background, let queued = pendingConfiguration {
                    pendingConfiguration = nil
                    if queued != value {
                        inFlightConfiguration = queued
                        currentNext = queued
                        continue
                    }
                }
                inFlightConfiguration = nil
                if !editingCarrier1 { draftCarrier1 = value.carrier1 }
                if !editingCarrier2 { draftCarrier2 = value.carrier2 }
                if !background { syncing = false }
                return
            } catch {
                guard generation == request else { return }
                loaded = false
                inFlightConfiguration = nil
                pendingConfiguration = nil
                if currentNext != nil {
                    await sync(nil, request: request)
                    guard generation == request else { return }
                }
                if !background { syncing = false }
                self.error = String(describing: error)
                return
            }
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
                      draft: Binding<String>, editing: FocusState<Bool>.Binding) -> some View {
        Section {
            radio(title, technology)
            if currentConfiguration[keyPath: technology] != .off {
                Toggle(VPhoneLocalization.text("Turn On This Line"), isOn: binding(power))
                TextField(VPhoneLocalization.text("Carrier Name"), text: draft)
                    .focused(editing)
                    .onSubmit {
                        editing.wrappedValue = false
                        commitCarriers()
                    }
                    .onChange(of: editing.wrappedValue) { _, focused in
                        if !focused { commitCarriers() }
                    }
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
                    Text("Relaunch Settings to show or hide Cellular. Network routing stays unchanged.", bundle: VPhoneLocalization.bundle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                line("Line 1", \.first, \.firstOn, draft: $draftCarrier1, editing: $editingCarrier1)
                line("Line 2", \.second, \.secondOn, draft: $draftCarrier2, editing: $editingCarrier2)
                Section {
                    Picker(VPhoneLocalization.text("Default Voice Line"), selection: binding(\.voice)) {
                        if currentConfiguration.registered.isEmpty { Text(VPhoneLocalization.text("None")).tag(0) }
                        ForEach(currentConfiguration.registered, id: \.self) { index in
                            Text(VPhoneLocalization.text(index == 1 ? "Line 1" : "Line 2")).tag(index)
                        }
                    }
                    .disabled(currentConfiguration.registered.count < 2)
                    Picker(VPhoneLocalization.text("Cellular Data"), selection: binding(\.data)) {
                        Text(VPhoneLocalization.text("Off")).tag(0)
                        ForEach(currentConfiguration.registered, id: \.self) { index in
                            Text(VPhoneLocalization.text(index == 1 ? "Line 1" : "Line 2")).tag(index)
                        }
                    }
                    .disabled(currentConfiguration.registered.isEmpty)
                    Button {
                        editingCarrier1 = false
                        editingCarrier2 = false
                        draftCarrier1 = VPhoneCellularConfiguration.defaultCarrier1
                        draftCarrier2 = VPhoneCellularConfiguration.defaultCarrier2
                        save(VPhoneCellularConfiguration.defaultConfiguration(enabled: currentConfiguration.enabled))
                    } label: {
                        Label {
                            Text("Reset", bundle: VPhoneLocalization.bundle)
                        } icon: { Image(systemName: "arrow.counterclockwise") }
                    }
                } header: {
                    Text("Cellular Services", bundle: VPhoneLocalization.bundle)
                }
            }
            .formStyle(.grouped)
            .disabled(!control.isConnected || !loaded)
            Divider()
            HStack {
                if !control.isConnected {
                    Text("Guest not connected", bundle: VPhoneLocalization.bundle)
                } else if syncing {
                    ProgressView().controlSize(.small)
                    Text("Syncing…", bundle: VPhoneLocalization.bundle)
                } else if let error {
                    Text(VPhoneLocalization.text(error)).foregroundStyle(.orange)
                    Button {
                        generation += 1
                        let request = generation
                        Task { await sync(nil, request: request) }
                    } label: {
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
            inFlightConfiguration = nil
            pendingConfiguration = nil
            guard control.isConnected else { return }
            await sync(nil, request: generation)
            // Settings can edit the lines while this panel stays open.
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                if loaded, !syncing, pendingConfiguration == nil {
                    await sync(nil, request: generation, background: true)
                }
            }
        }
    }
}
