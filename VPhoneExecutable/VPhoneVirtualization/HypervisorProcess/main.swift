// vphone-hv — the Full-SIP Hypervisor.framework virtual iPhone process.
//
// Carries ONLY the public `com.apple.security.hypervisor` entitlement (zero
// private virtualization entitlements), and shares 100% of host services and
// AppKit/SwiftUI UI with `vphone-vm` through `VPhoneVirtualMachineKit`.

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

// 3. Shared VPhoneVirtualMachineKit host services + GUI/headless launch.
signal(SIGPIPE, SIG_IGN)
setvbuf(stdout, nil, _IOLBF, 0)

let hypervisorHooks = VPhoneHypervisorHooks(
    sessionCreate: vphone_hv_session_create,
    sessionStart: vphone_hv_session_start,
    sessionStop: vphone_hv_session_stop,
    sessionDestroy: vphone_hv_session_destroy,
    sessionIsRunning: vphone_hv_session_is_running,
    sessionPause: vphone_hv_session_pause,
    sessionResume: vphone_hv_session_resume,
    sessionIsPaused: vphone_hv_session_is_paused,
    sessionSetNetLink: vphone_hv_session_set_net_link,
    sessionGetNetLink: vphone_hv_session_get_net_link,
    sessionBalloonQuery: vphone_hv_session_balloon_query,
    sessionBalloonConfigure: vphone_hv_session_balloon_configure,
    sessionGetGdbPort: vphone_hv_session_get_gdb_port,
    sessionGetRamView: vphone_hv_session_get_ram_view,
    sessionSetMetalLayer: vphone_hv_session_set_metal_layer,
    sessionSetUIVisible: vphone_hv_session_set_ui_visible,
    sessionPresentExistingFrame: vphone_hv_session_present_existing_frame,
    sessionCopyCGImage: vphone_hv_session_copy_cgimage,
    sessionGetDisplaySize: vphone_hv_session_get_display_size,
    sessionGetFrameCount: vphone_hv_session_get_frame_count,
    sessionSendTouch: vphone_hv_session_send_touch,
    sessionSendKey: vphone_hv_session_send_key,
)

VPhoneGuestApp.run(
    VPhoneBootCommand.parseOrExit(),
    defaultBackend: .hypervisor,
    hypervisorHooks: hypervisorHooks,
)
