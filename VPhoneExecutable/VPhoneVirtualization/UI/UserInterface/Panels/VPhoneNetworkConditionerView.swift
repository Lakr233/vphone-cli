import SwiftUI
import VPhoneCoreKit

// MARK: - Session settings shared by the panel and vphone.sock

@MainActor
final class VPhoneNetworkConditioner: ObservableObject {
    private weak var network: VPhoneUserspaceNetwork?
    @Published private(set) var value = VPhoneNetworkCondition()
    var onActivityChange: ((Bool) -> Void)?

    init(_ network: VPhoneUserspaceNetwork) {
        self.network = network
    }

    var status: [String: Any] { value.status }

    @discardableResult
    func update(_ params: [String: Any]) -> Bool {
        guard let next = value.updating(params) else { return false }
        guard next != value else { return true }
        network?.setCondition(next)
        value = next
        onActivityChange?(next.enabled)
        return true
    }
}

// MARK: - Network Conditioner

struct VPhoneNetworkConditionerView: View {
    @ObservedObject var model: VPhoneNetworkConditioner
    @State private var invalid = false

    private func binding<T>(_ key: String, _ path: KeyPath<VPhoneNetworkCondition, T>) -> Binding<T> {
        Binding(get: { model.value[keyPath: path] }, set: { model.update([key: $0]) })
    }

    private func field(_ title: String, _ key: String, _ path: KeyPath<VPhoneNetworkCondition, Double>, _ unit: String) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Text(VPhoneLocalization.text(title))
            Spacer()
            NumberField(value: model.value[keyPath: path]) { number in
                invalid = !model.update([key: number])
            }
            .accessibilityLabel(VPhoneLocalization.text(title) + " (" + unit + ")")
            Text(verbatim: unit).foregroundStyle(.secondary).frame(width: 42, alignment: .leading)
        }
    }

    // Keep incomplete decimal input private until Return or focus loss.
    private struct NumberField: View {
        let value: Double
        let submit: (Double) -> Void
        @State private var draft: String?
        @FocusState private var focused: Bool

        private func commit() {
            guard let draft else { return }
            self.draft = nil
            let raw = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            let separator = Locale.current.decimalSeparator ?? "."
            let normalized = raw.replacingOccurrences(of: separator, with: ".")
            submit(Double(normalized) ?? .nan)
        }

        var body: some View {
            let text = Binding(get: {
                draft ?? value.formatted(.number.grouping(.never).precision(.fractionLength(0 ... 6)))
            }, set: { draft = $0 })
            TextField("", text: text)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .frame(width: 100)
                .focused($focused)
                .onSubmit(commit)
                .onChange(of: focused) { _, active in if !active { commit() } }
                .onChange(of: value) { _, _ in draft = nil }
        }
    }

    var body: some View {
        Form {
            Section {
                Toggle(VPhoneLocalization.text("Enable Network Conditioning"), isOn: binding("enabled", \.enabled))
                Toggle(VPhoneLocalization.text("Offline"), isOn: binding("offline", \.offline))
                    .disabled(!model.value.enabled)
                Picker(VPhoneLocalization.text("Profile"), selection: binding("profile", \.profile)) {
                    ForEach(VPhoneNetworkCondition.presets) { preset in
                        Text(VPhoneLocalization.text(preset.name)).tag(preset.id)
                    }
                    Divider()
                    Text(VPhoneLocalization.text("Custom")).tag("custom")
                }
            } footer: {
                Text(VPhoneLocalization.text("Applies only to this VM until restart. Zero Mbps means unlimited."))
            }
            Section(VPhoneLocalization.text("Bandwidth")) {
                VStack(spacing: 4) {
                    field("Download", "download_mbps", \.downloadMbps, "Mbps")
                    Divider()
                    field("Upload", "upload_mbps", \.uploadMbps, "Mbps")
                }
            }
            Section(VPhoneLocalization.text("Latency")) {
                VStack(spacing: 4) {
                    field("Inbound", "inbound_ms", \.inboundMS, "ms")
                    Divider()
                    field("Outbound", "outbound_ms", \.outboundMS, "ms")
                    Divider()
                    field("Jitter", "jitter_ms", \.jitterMS, "ms")
                }
            }
            Section(VPhoneLocalization.text("Packet Loss")) {
                VStack(spacing: 4) {
                    field("Inbound", "inbound_loss", \.inboundLoss, "%")
                    Divider()
                    field("Outbound", "outbound_loss", \.outboundLoss, "%")
                }
            }
        }
        .formStyle(.grouped)
        .controlSize(.small)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                Button { model.update(["reset": true]) } label: {
                    Label(VPhoneLocalization.text("Reset"), systemImage: "arrow.counterclockwise")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
            .background(.bar)
        }
        .alert(VPhoneLocalization.text("Invalid network setting"), isPresented: $invalid) {
            Button(VPhoneLocalization.text("OK"), role: .cancel) {}
        } message: {
            Text(VPhoneLocalization.text("Use 0 or 0.001–10000 Mbps, 0–10000 ms, or 0–100% loss."))
        }
    }
}
