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
        return try VPhoneGuestLaunchPlanner()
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
        Checks for macOS 15.2 or later, a Mac that is not itself a VM, and a vphone-hv \
        beside this command that carries the hypervisor entitlement.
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
