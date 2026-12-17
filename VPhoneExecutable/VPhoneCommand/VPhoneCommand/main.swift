// vphone-cli — the user-facing entry point.
//
// This binary carries no entitlements at all, which is the whole point: it
// launches normally on any host, so it is always available to explain what is
// wrong and to arrange whatever the actual work needs. The private
// virtualization entitlements live on `vphone-vm`, which this starts as a
// child when a boot is asked for.
//
// Booting used to happen right here — the process parsed `boot` and then
// became the NSApplication itself, which is why the top-level binary had to
// carry the entitlements and could not start without an AMFI bypass already
// running.

import ArgumentParser
import Foundation
import VPhoneCoreKit

// Restore, guest RPC and child-process plumbing all write to descriptors whose
// far end may already be gone. Make that an EPIPE error, not a silent exit.
signal(SIGPIPE, SIG_IGN)

// One line at a time through a pipe too (`| tee`, Launchpad), so an error on
// stderr follows the steps that led to it instead of coming before them.
setvbuf(stdout, nil, _IOLBF, 0)

do {
    let command = try VPhoneCommand.parseAsRoot()

    switch command {
    case let boot as VPhoneBootCommand:
        // `boot` is a request for a guest, not work this process does. Hand it
        // to the selected backend (`vphone-hv` by default, or `vphone-vm` for
        // `--dfu` / `--backend pv3`) and report back whatever it exits with.
        let manifest = try VPhoneVirtualMachineManifest.load(from: boot.config)
        let bundle = VPhoneBundle(url: boot.config.deletingLastPathComponent(), manifest: manifest)
        let backend: VPhoneBackend = boot.dfu ? .pv3 : (boot.backend ?? manifest.effectiveBackend)
        if boot.dfu, boot.backend == .hypervisor {
            throw ValidationError("--dfu requires --backend pv3 (vphone-vm).")
        }
        let status: Int32
        switch backend {
        case .hypervisor:
            try VPhoneHypervisorBootPlanner.validateUnsupportedOptions(boot: boot)
            let unsupportedFeatures = VPhoneHypervisorBootPlanner.unsupportedManifestFeatures(for: bundle.manifest)
            if !unsupportedFeatures.isEmpty {
                let list = unsupportedFeatures.joined(separator: ", ")
                let verb = unsupportedFeatures.count == 1 ? "is" : "are"
                let pronoun = unsupportedFeatures.count == 1 ? "it" : "them"
                fputs(
                    "warning: \(list) \(verb) not supported by the hypervisor backend (vphone-hv) and will be ignored; switch with `vphone-cli vm config \(bundle.name) --backend pv3` to use \(pronoun).\n",
                    stderr,
                )
            }
            try VPhoneHypervisorBootPlanner.stageFirmwareIfNeeded(for: bundle)
            var userspaceNetwork: VPhoneUserspaceNetwork?
            var netFD: Int32?
            var inheritedFDs: [Int32] = []
            defer { userspaceNetwork?.stop() }
            if let netConfig = try VPhoneNetworking.userspaceConfiguration(
                for: bundle.manifest.networkConfig,
                vmName: bundle.name,
                vmID: VPhoneRestoreOperations.resolveUDID(bundle: bundle),
            ) {
                var guestFD: Int32 = -1
                let network = try VPhoneUserspaceNetwork(
                    configuration: netConfig,
                    guestFileDescriptorOut: &guestFD,
                )
                _ = fcntl(guestFD, F_SETFD, fcntl(guestFD, F_GETFD, 0) & ~FD_CLOEXEC)
                network.start()
                userspaceNetwork = network
                netFD = guestFD
                inheritedFDs.append(guestFD)
            }
            let hvArgs = try VPhoneHypervisorBootPlanner.arguments(
                for: bundle,
                boot: boot,
                netFileDescriptor: netFD,
            )
            status = try VPhoneGuestLaunchPlanner(backend: .hypervisor).run(
                hvArgs,
                cwd: bundle.url,
                inheritedFileDescriptors: inheritedFDs,
            )
        case .pv3:
            status = try VPhoneGuestLaunchPlanner(backend: .pv3).run(boot.bootArguments)
        }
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
