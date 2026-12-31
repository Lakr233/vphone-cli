import ArgumentParser
import Foundation
import VPhoneCoreKit

// MARK: - network

/// The NIC of a running VM: show it, switch its network mode, unplug and replug
/// it, or condition its traffic. A mode switch is saved for the next launch;
/// link and conditioner changes last until the VM stops.
struct VPhoneVirtualMachineNetworkCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "network",
        abstract: "Inspect the NIC, change link state, or condition VM traffic",
        discussion: """
        Without options, prints the NIC's state. --mode switches the running VM to nat, tunnel \
        or none without restarting it, and saves the choice for the next launch. --link down \
        unplugs the guest's cable and --link up plugs it back in; the guest sees the link drop \
        and come back. Neither --link nor conditioner options are saved.
        """,
    )

    @OptionGroup var lib: VPhoneLibraryOption
    @Argument(help: "VM name") var name: String?
    @Option(name: .long, help: "up | down") var link: String?
    @Option(name: .long, help: "nat | tunnel | none: switch the running VM's network now, saved for the next launch")
    var mode: String?
    @Flag(name: .shortAndLong, help: "Emit JSON") var json = false

    @Option(help: "Apply a network profile: \(VPhoneNetworkCondition.presets.map(\.id).joined(separator: ", "))")
    var profile: String?
    @Option(help: "Download limit in Mbps (0 for unlimited)") var download: Double?
    @Option(help: "Upload limit in Mbps (0 for unlimited)") var upload: Double?
    @Option(help: "One-way delay in ms, both directions") var latency: Double?
    @Option(help: "Override inbound delay in ms") var inboundLatency: Double?
    @Option(help: "Override outbound delay in ms") var outboundLatency: Double?
    @Option(help: "Variation in ms, both directions") var jitter: Double?
    @Option(help: "Packet loss percentage, both directions") var loss: Double?
    @Option(help: "Override inbound loss percentage") var inboundLoss: Double?
    @Option(help: "Override outbound loss percentage") var outboundLoss: Double?
    @Flag(help: "Drop all traffic without unplugging the NIC") var offline = false
    @Flag(help: "Clear offline mode") var online = false
    @Flag(help: "Resume the saved session settings") var enableConditioner = false
    @Flag(help: "Bypass conditioning without clearing values") var disableConditioner = false
    @Flag(help: "Disable conditioning and clear all values") var resetConditioner = false

    private func conditionerSettings() throws -> [String: Any] {
        var settings: [String: Any] = [:]
        settings["profile"] = profile
        settings["download_mbps"] = download
        settings["upload_mbps"] = upload
        settings["inbound_ms"] = inboundLatency ?? latency
        settings["outbound_ms"] = outboundLatency ?? latency
        settings["jitter_ms"] = jitter
        settings["inbound_loss"] = inboundLoss ?? loss
        settings["outbound_loss"] = outboundLoss ?? loss
        guard !(online && offline), !(enableConditioner && disableConditioner),
              !(disableConditioner && (offline || online || !settings.isEmpty)),
              !(resetConditioner && (enableConditioner || disableConditioner || online || offline || !settings.isEmpty))
        else { throw ValidationError("Conflicting network conditioner options.") }
        if offline || online || profile != nil { settings["offline"] = offline }
        if !settings.isEmpty || enableConditioner || disableConditioner { settings["enabled"] = !disableConditioner }
        if resetConditioner { settings["reset"] = true }
        guard settings.isEmpty || link == nil else {
            throw ValidationError("Use --link separately from conditioner options.")
        }
        guard VPhoneNetworkCondition().updating(settings) != nil else {
            throw ValidationError("Invalid profile or value. Use 0 or 0.001–10000 Mbps, 0–10000 ms, or 0–100% loss.")
        }
        return settings
    }

    func run() throws {
        let settings = try conditionerSettings()

        if let link, link != "up", link != "down" {
            throw ValidationError("--link must be up or down.")
        }
        if let mode, !["nat", "tunnel", "none"].contains(mode) {
            throw ValidationError("--mode must be nat, tunnel or none.")
        }
        if mode != nil, !settings.isEmpty || link != nil {
            throw ValidationError("Use --mode separately from link and conditioner options.")
        }
        let name = try VPhoneVirtualMachineSelection.resolveExisting(name, in: lib.library)
        let bundle = try lib.library.bundle(named: name)
        let socketPath = bundle.url.appendingPathComponent("vphone.sock").path

        var request: [String: Any] = ["t": "network"]
        request["link"] = link
        request["mode"] = mode
        if !settings.isEmpty {
            request = ["t": "network.conditioner", "settings": settings]
        }

        guard let reply = VPhoneControlSocket.send(request, socketPath: socketPath, timeout: 10) else {
            throw ValidationError("\(name) is not running, or its control socket does not answer. Start it with vm launch.")
        }
        guard reply["ok"] as? Bool == true, let status = reply["result"] as? [String: Any] else {
            throw ValidationError(reply["error"] as? String ?? "the VM refused the request")
        }
        if let mode {
            // Older VMs ignore the mode field and answer with their usual status.
            guard let active = status["mode"] as? String else {
                throw ValidationError("The running VM did not confirm the network mode. Restart it with an updated vphone-hv.")
            }
            guard active == mode else {
                throw ValidationError("Requested network mode \(mode), but the VM reported \(active).")
            }
        }
        if status["proxying_disabled"] as? Bool == true {
            FileHandle.standardError.write(Data("proxying disabled (requires tunnel mode)\n".utf8))
        }

        if json {
            let data = try JSONSerialization.data(withJSONObject: status, options: [.prettyPrinted, .sortedKeys])
            print(String(decoding: data, as: UTF8.self))
            return
        }
        if let values = settings.isEmpty ? status["conditioner"] as? [String: Any] : status {
            let enabled = values["enabled"] as? Bool == true
            let offline = values["offline"] as? Bool == true
            let state = enabled ? (offline ? "offline" : "on") : "off"
            print("conditioner: \(state) (\(values["profile"] as? String ?? "custom"))")
            func number(_ key: String) -> String { (values[key] as? NSNumber)?.stringValue ?? "?" }
            print("down/up:     \(number("download_mbps"))/\(number("upload_mbps")) Mbps (0 = unlimited)")
            print("delay in/out: \(number("inbound_ms"))/\(number("outbound_ms")) ms, jitter \(number("jitter_ms")) ms")
            print("loss in/out:  \(number("inbound_loss"))/\(number("outbound_loss"))%")
        }
        if !settings.isEmpty { return }
        if let mode = status["mode"] as? String {
            print("mode:       \(mode)")
        }
        guard status["device"] as? Bool == true else {
            if status["mode"] as? String == "none" {
                print("link:       down")
            } else {
                print("\(name): no network device")
            }
            return
        }
        print("link:       \(status["link"] as? String ?? "?")")
        print("attached:   \(status["attachment"] as? String ?? "?")")
        if let configured = status["configured"] as? String {
            print("configured: \(configured)")
        }
        if let guest = status["guest_ipv4"] as? String, !guest.isEmpty {
            print("guest:      \(guest)")
        }
        for forward in status["forwards"] as? [String] ?? [] {
            print("forward:    \(forward)")
        }
        if let name = status["local_host_name"] as? String, !name.isEmpty {
            print("mdns:       \(name)")
        }
    }
}
