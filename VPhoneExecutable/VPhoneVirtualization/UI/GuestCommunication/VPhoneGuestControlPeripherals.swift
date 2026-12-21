import Darwin
import Foundation
import os
import VPhoneCoreKit

// MARK: - Peripherals & Diagnostics

extension VPhoneGuestControl {
    func spawnDiagnostic(
        executable: String,
        arguments: [String] = [],
        timeout: Double = 3
    ) async throws -> [String: Any] {
        // The names from before the renames, which every vphoned answers:
        // a machine keeps its older vphoned until it is redeployed.
        try await call("process.spawn", params: [
            "executable": executable,
            "arguments": arguments,
            "timeout_seconds": timeout,
        ])
    }

    /// Finds poster wallpaper extension processes from a fresh process list.
    /// The returned rows are intentionally raw: scene/display inspection must
    /// happen in the extension process in a later, instrumented step.
    func discoverPosterExtensionProcesses() async throws -> [[String: Any]] {
        let result = try await spawnDiagnostic(
            executable: "ps",
            arguments: ["-axo", "pid=,ppid=,args="],
        )
        guard let text = result["stdout"] as? String else { return [] }
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(maxSplits: 2, whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard fields.count == 3, let pid = Int(fields[0]), let ppid = Int(fields[1]) else { return nil }
            let command = fields[2]
            guard command.localizedCaseInsensitiveContains("poster") ||
                  command.localizedCaseInsensitiveContains("wallpaper") else { return nil }
            return ["pid": pid, "ppid": ppid, "command": command]
        }
    }

    /// Requests one read-only FBScene/display sample from the admitted guest
    /// helper. Unavailable is a normal result until the helper payload exists.
    func inspectPosterExtension(pid: Int) async throws -> [String: Any] {
        try await call("poster.inspect", params: ["pid": pid])
    }

    /// `callAfterQueuedInput`, but a refusal from vphoned is thrown as
    /// `GuestRPCFailure` with its whole error object, for a caller that passes
    /// it on (`vphone.sock`'s `rpc`).
    func homePodDisplaySnapshot() async throws -> (
        geometry: VPhoneHomePodDisplayGeometry,
        frame: VPhoneHomePodDisplayFrame
    )? {
        let state = try await rpc("homepod.display.state", params: [:], limits: .homePodDisplay)
        guard state["available"] as? Bool == true else { return nil }
        guard let geometry = state["geometry"] as? [String: Any],
              let x = geometry["x"] as? [Double], let y = geometry["y"] as? [Double],
              let rings = geometry["rings"] as? [UInt32],
              let bitDepth = state["bit_depth"] as? Int,
              let version = state["hardware_version"] as? UInt32,
              let displays = state["displays"] as? [[String: Any]], !displays.isEmpty,
              let plus = state["plus"] as? Double, let minus = state["minus"] as? Double,
              let generation = state["generation"] as? UInt64
        else { throw ControlError.protocolError("invalid HomePod display snapshot") }
        let layout = try VPhoneHomePodDisplayGeometry(
            xCoordinates: x, yCoordinates: y, rings: rings, bitDepth: bitDepth, hardwareVersion: version
        )
        let banks = try displays.map { display -> [[Double]] in
            guard let pixels = display["pixels"] as? [[Double]] else {
                throw ControlError.protocolError("missing HomePod LED bank")
            }
            return pixels
        }
        let frame = try VPhoneHomePodDisplayFrame(
            banks: banks, plusBrightness: plus, minusBrightness: minus, generation: generation
        )
        guard frame.matches(layout) else {
            throw ControlError.protocolError("HomePod display frame does not match its geometry")
        }
        return (layout, frame)
    }

    func clipboardGet() async throws -> ClipboardContent {
        let (info, image) = try await sendRequest(["t": "clipboard_get"])
        return ClipboardContent(
            text: info["text"] as? String,
            types: info["types"] as? [String] ?? [],
            hasImage: info["has_image"] as? Bool ?? false,
            changeCount: info["change_count"] as? Int ?? 0,
            imageData: image,
        )
    }

    /// The guest clipboard without its image, read after the input already
    /// queued so it sees the effect of a key sent before it.
    func clipboardInfoAfterQueuedInput() async throws -> ClipboardContent {
        let info = try await callAfterQueuedInput("clipboard.get")
        return ClipboardContent(
            text: info["text"] as? String,
            types: info["types"] as? [String] ?? [],
            hasImage: info["has_image"] as? Bool ?? false,
            changeCount: info["change_count"] as? Int ?? 0,
            imageData: nil,
        )
    }

    /// The guest clipboard image as PNG.
    func clipboardImagePNG() async throws -> Data {
        let response = try await http(method: "GET", path: "/v1/clipboard/image")
        guard response.status == 200 else { throw try httpError(response) }
        return response.body
    }

    func clipboardSet(text: String) async throws {
        _ = try await call("clipboard.set", params: ["text": text])
    }

    func clipboardSet(imageData: Data) async throws {
        let response = try await http(
            method: "PUT",
            path: "/v1/clipboard/image",
            body: imageData,
            contentType: "application/octet-stream",
            limits: .upload,
        )
        guard response.status == 200 else { throw try httpError(response) }
    }

    func sendLocation(
        latitude: Double,
        longitude: Double,
        altitude: Double,
        horizontalAccuracy: Double,
        verticalAccuracy: Double,
        speed: Double,
        course: Double,
    ) {
        var params: [String: Any] = [
            "latitude": latitude, "longitude": longitude, "altitude": altitude,
            "horizontal_accuracy": horizontalAccuracy, "vertical_accuracy": verticalAccuracy,
        ]
        // CoreLocation uses negative values for unavailable speed and course.
        // IcliKit expects those fields to be absent in that case.
        if speed >= 0 {
            params["speed"] = speed
        }
        if course >= 0 {
            params["course"] = course
        }
        enqueueLocation("location.set", params: params)
    }

    func sendLocationStop() {
        enqueueLocation("location.clear")
    }

    func enqueueLocation(_ method: String, params: [String: Any] = [:]) {
        locationGeneration &+= 1
        let generation = locationGeneration
        let previous = orderedLocation
        orderedLocation = Task {
            await previous?.value
            guard !Task.isCancelled, generation == locationGeneration else { return }
            do {
                _ = try await call(method, params: params)
            } catch {
                print("[control] \(method): \(error)")
                onLocationFailure?(error)
            }
        }
    }

}

// MARK: - Network

extension VPhoneGuestControl {
    /// Hold en0 to `setting`. vphoned leaves a configuration the user made in
    /// the guest alone when asked for DHCP, so this only ever undoes its own.
    func applyGuestIPv4(_ setting: VPhoneGuestIPv4Setting) async {
        do {
            let result = try await call("network.ipv4.set", params: setting.parameters)
            if result["changed"] as? Bool == true {
                print("[network] guest en0 set to \(setting)")
            }
        } catch {
            print("[network] could not set guest en0 to \(setting): \(error)")
        }
    }
}

extension VPhoneGuestControl {
    /// Hold the guest's mDNS name to `name`, or with nil put back the name
    /// vphoned replaced. A name the user set in the guest is never touched.
    func applyGuestLocalHostName(_ name: String?) async {
        do {
            let result = try await call("network.hostname.set", params: ["local_host_name": name ?? NSNull()])
            if result["changed"] as? Bool == true {
                print("[network] guest mDNS name \(name.map { "set to \($0).local" } ?? "restored")")
            }
        } catch {
            print("[network] could not set the guest's mDNS name: \(error)")
        }
    }
}

extension VPhoneGuestControl {
    /// Pin the guest's device name to `name`, what Xcode, devicectl and Finder
    /// show, or with nil give the guest its own back. vphoned stores it where
    /// the guest's hooks read it at every boot, and applies it at once.
    func applyGuestDeviceName(_ name: String?) async {
        do {
            let result = try await call("device.name.set", params: ["name": name ?? NSNull()])
            if result["changed"] as? Bool == true {
                print("[device] guest device name \(name.map { "set to \($0)" } ?? "restored to its own")")
            }
        } catch {
            print("[device] could not set the guest's device name: \(error)")
        }
    }
}

extension VPhoneGuestControl {
    /// Replace the names vphoned has the guest resolve locally; an empty list
    /// withdraws them.
    func applyGuestStaticNames(_ entries: [VPhoneNetworking.StaticName]) async {
        do {
            let result = try await call("network.static_names.set", params: ["entries": entries.map(\.parameters)])
            if result["changed"] as? Bool == true {
                let lines = entries.map { "\($0.address) \($0.names.joined(separator: " "))" }
                print("[network] guest resolves \(lines.isEmpty ? "no names locally" : lines.joined(separator: ", "))")
            }
        } catch {
            print("[network] could not set the guest's local names: \(error)")
        }
    }
}
