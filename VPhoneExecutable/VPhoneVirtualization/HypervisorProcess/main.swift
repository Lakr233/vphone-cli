// vphone-hv — the process that runs a guest on Hypervisor.framework.
//
// Carries only the public `com.apple.security.hypervisor` entitlement, so it
// runs with SIP fully enabled. The unentitled vphone-cli starts this process
// for the boot; the VMM itself is `libvphone_hv.a`, and the host services and
// AppKit/SwiftUI UI are `VPhoneVirtualMachineKit`.

import ArgumentParser
import Darwin
import Foundation
import VPhoneCoreKit
import VPhoneHypervisorEmbed
import VPhoneVirtualMachineKit

// 1. Pre-AppKit SEP coprocessor worker subprocess (`--sep-worker ...`).
if CommandLine.argc >= 2,
   let firstArg = CommandLine.unsafeArgv[1],
   String(cString: firstArg) == "--sep-worker"
{
    exit(vphone_hv_sep_worker_main(CommandLine.argc, CommandLine.unsafeArgv))
}

// 2. Standalone low-level C CLI mode (`--fw-dir ...`).
if CommandLine.arguments.dropFirst().contains("--fw-dir") {
    exit(vphone_hv_cli_main(CommandLine.argc, CommandLine.unsafeArgv))
}

// 3. Host services + GUI/headless launch.

// This process writes to sockets and pipes whose far end can vanish at any time:
// the guest network's host connections, vphone.sock clients, the camera and
// control channels. A write to a closed one raises SIGPIPE, whose default action
// kills the process and the guest with it. Ignore it once for the whole process
// so every such write fails with EPIPE, which each caller already handles.
signal(SIGPIPE, SIG_IGN)

// One line at a time when redirected to a file or pipe too, so a launch log is
// readable while the guest runs instead of only after the process exits.
setvbuf(stdout, nil, _IOLBF, 0)

VPhoneGuestApp.run(VPhoneBootCommand.parseOrExit())
