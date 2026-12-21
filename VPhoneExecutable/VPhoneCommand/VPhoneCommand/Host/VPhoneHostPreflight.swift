import ArgumentParser
import Foundation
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
            throw Refusal("\(name) needs an Apple M2 chip or newer, which this Mac does not have. On M1, use a vphone 2.x release.")
        }
        return try VPhoneGuestLaunchPlanner()
    }

    /// False only on the Apple chips `vphone-hv` has not been run on: the A12Z
    /// of the Developer Transition Kit and M1 with its Pro, Max and Ultra parts.
    /// `vphone-hv` runs the guest at EL1 and never enables nested EL2, so it
    /// does not need FEAT_NV2 (M3 and newer); on M2 a restore and a full iOS
    /// boot to the Home Screen were checked. Any other family passes, so a chip
    /// newer than this build does too. When `hw.cpufamily` cannot be read, this
    /// stays out of the way and `vphone-hv` reports what it finds.
    static func chipRunsGuests() -> Bool {
        var family: UInt32 = 0
        var size = MemoryLayout<UInt32>.size
        guard sysctlbyname("hw.cpufamily", &family, &size, nil, 0) == 0 else { return true }
        return !familiesBeforeM2.contains(family)
    }

    static let familiesBeforeM2: Set<UInt32> = [
        UInt32(CPUFAMILY_ARM_VORTEX_TEMPEST),
        UInt32(CPUFAMILY_ARM_FIRESTORM_ICESTORM),
    ]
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
        Checks for macOS 15.2 or later, a Mac that is not itself a VM, an Apple M2 chip or \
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
