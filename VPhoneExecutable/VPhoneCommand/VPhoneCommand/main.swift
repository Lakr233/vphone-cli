// vphone-cli — the user-facing entry point.
//
// This binary carries no entitlements at all, which is the whole point: it
// launches normally on any host, so it is always available to explain what is
// wrong. The hypervisor entitlement lives on `vphone-hv`, which this starts as
// a child when a boot is asked for.

import ArgumentParser
import Foundation
import VPhoneCoreKit

// Restore, guest RPC and child-process plumbing all write to descriptors whose
// far end may already be gone. Make that an EPIPE error, not a silent exit.
signal(SIGPIPE, SIG_IGN)

// One line at a time through a pipe too (`| tee`, Launchpad), so an error on
// stderr follows the steps that led to it instead of coming before them.
setvbuf(stdout, nil, _IOLBF, 0)

VPhoneWorkFolderGuard.shared.use(
    executable: VPhoneResources.runningExecutable(),
    arguments: [VPhoneWorkFolderGuardCommand._commandName],
)

do {
    let command = try VPhoneCommand.parseAsRoot()

    switch command {
    case let boot as VPhoneBootCommand:
        // `boot` is a request for a guest, not work this process does. Hand it
        // to `vphone-hv` and report back whatever it exits with.
        let manifest = try VPhoneVirtualMachineManifest.load(from: boot.config)
        let bundle = VPhoneBundle(url: boot.config.deletingLastPathComponent(), manifest: manifest)
        try boot.requireDiskSupport(of: bundle)
        if let snapDir = boot.snapshotLoad, !snapDir.isEmpty {
            try VPhoneBundleActivity.requireStopped(bundle)
        } else if !boot.dfu {
            try VPhoneHypervisorBootPlanner.stageFirmwareIfNeeded(for: bundle)
        }
        let cwd: URL? = boot.vphonedBin == ".vphoned.signed" ? bundle.url : nil
        let status = try VPhoneGuestLaunchPlanner().run(boot.bootArguments, cwd: cwd)
        if status != 0 {
            throw ExitCode(status)
        }

    default:
        var runnable = command
        try runnable.run()
    }
} catch {
    VPhoneCommand.exit(withError: error)
}
