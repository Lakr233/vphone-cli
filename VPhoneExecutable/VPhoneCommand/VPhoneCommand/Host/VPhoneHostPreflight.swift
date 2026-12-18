import ArgumentParser
import Foundation
import VPhoneCoreKit

/// The launch gate shared by direct boot and VM-library boot. It checks the
/// entitled companion itself, so an unentitled Command starting successfully does
/// not give a false positive.
enum VPhoneHostPreflight {
    static func check(backend: VPhoneBackend = .default) throws -> VPhoneGuestLaunchPlanner {
        let probe = try VPhoneProcessRunner.runCapturing(
            URL(fileURLWithPath: "/usr/sbin/sysctl"), ["-n", "kern.hv_vmm_present"],
        )
        if probe.succeeded,
           probe.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
        {
            throw ValidationError("This Mac is running inside a VM, so \(backend.executableName) cannot start a guest. Run it on a macOS host that is not itself a VM.")
        }
        return try VPhoneGuestLaunchPlanner(backend: backend)
    }
}

struct VPhoneHostCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "host",
        subcommands: [VPhoneHostPreflightCommand.self],
    )
}

struct VPhoneHostPreflightCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "preflight",
        abstract: "Check whether the VM binary for a backend can launch on this host",
    )

    @Option(help: "Virtualization backend to check: hypervisor (default, Full-SIP) | pv3 (Virtualization.framework PV=3)")
    var backend: VPhoneBackend = .default

    @Flag(help: "Suppress the success message") var quiet = false

    func run() throws {
        _ = try VPhoneHostPreflight.check(backend: backend)
        if !quiet {
            print("Host preflight passed: \(backend.executableName) can launch (\(backend.rawValue))")
        }
    }
}
