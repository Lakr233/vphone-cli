import ArgumentParser
import Foundation
import Hypervisor
import VPhoneCoreKit

/// The launch gate shared by direct boot, VM-library boot and `vm create`. It
/// checks this Mac and the entitled `vphone-hv` itself, so an unentitled
/// Command starting successfully does not give a false positive.
enum VPhoneHostPreflight {
    /// Printed as one `Error: …` line, without the usage text a
    /// `ValidationError` adds; Launchpad shows it as it is.
    struct Refusal: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static func check() throws -> VPhoneGuestLaunchPlanner {
        let name = VPhoneGuestLaunchPlanner.executableName
        let system = ProcessInfo.processInfo
        guard system.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 15, minorVersion: 2, patchVersion: 0)) else {
            let version = system.operatingSystemVersion
            throw Refusal(
                "\(name) needs macOS 15.2 or later. This Mac runs macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion).",
            )
        }
        let probe = try VPhoneProcessRunner.runCapturing(
            URL(fileURLWithPath: "/usr/sbin/sysctl"), ["-n", "kern.hv_vmm_present"],
        )
        if probe.succeeded,
           probe.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
        {
            throw Refusal("This Mac is running inside a VM, so \(name) cannot start a guest. Run it on a macOS host that is not itself a VM.")
        }
        guard chipRunsGuests() else {
            throw Refusal("\(name) needs an Apple M3 chip or newer, which this Mac does not have. On M1 and M2, use a vphone 2.x release.")
        }
        return try VPhoneGuestLaunchPlanner()
    }

    /// False only when Hypervisor.framework answers that this chip has no
    /// nested EL2 (FEAT_NV2), which Apple M3 and newer have. The query needs
    /// no entitlement: an unsigned probe got the answer on an M4 (macOS 27.2).
    /// The maximum IPA size comes from the same capability read, so its
    /// success shows that "no" is the chip's answer rather than a failed read;
    /// when the read fails, this stays out of the way and `vphone-hv` reports
    /// what it finds.
    static func chipRunsGuests() -> Bool {
        var supported = false
        guard hv_vm_config_get_el2_supported(&supported) == HV_SUCCESS, !supported else {
            return true
        }
        var ipaBits: UInt32 = 0
        return hv_vm_config_get_max_ipa_size(&ipaBits) != HV_SUCCESS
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
        abstract: "Check whether vphone-hv can start a guest on this Mac",
        discussion: """
        Checks for macOS 15.2 or later, a Mac that is not itself a VM, an Apple M3 chip or \
        newer, and a vphone-hv beside this command that carries the hypervisor entitlement.
        """,
    )

    @Flag(help: "Suppress the success message") var quiet = false

    func run() throws {
        _ = try VPhoneHostPreflight.check()
        if !quiet {
            print("Host preflight passed: \(VPhoneGuestLaunchPlanner.executableName) can launch")
        }
    }
}
