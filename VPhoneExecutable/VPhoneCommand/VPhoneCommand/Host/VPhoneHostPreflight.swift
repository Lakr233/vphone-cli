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

    static let minimumRunnableFloor = OperatingSystemVersion(majorVersion: 15, minorVersion: 2, patchVersion: 0)
    static let supportedFloor = OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)

    static func check() throws -> VPhoneGuestLaunchPlanner {
        let name = VPhoneGuestLaunchPlanner.executableName
        let system = ProcessInfo.processInfo
        let version = system.operatingSystemVersion
        let versionText = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        guard system.isOperatingSystemAtLeast(minimumRunnableFloor) else {
            throw Refusal(
                "\(name) needs macOS 26 or later (minimum runnable runtime: macOS 15.2). This Mac runs macOS \(versionText).",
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
        let planner = try VPhoneGuestLaunchPlanner()
        if !system.isOperatingSystemAtLeast(supportedFloor) {
            fputs(
                "warning: \(name) is tested and supported on macOS 26 or later (this Mac runs macOS \(versionText)). Errors and bug reports on older macOS versions are not supported.\n",
                stderr,
            )
        }
        return planner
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
        Checks for macOS 26 or later (tested and supported; older macOS releases \
        are unsupported), a Mac that is not itself a VM, and a vphone-hv \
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
