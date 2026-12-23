// VPhoneCustomFirmwareMachOVerbsCommand.swift — `cfw` verbs for the standalone Mach-O patchers.
//
// Six faces over `FirmwarePatcher/CustomFirmware/ExecutablePatches/`, replacing
// `"$PYTHON3" scripts/patchers/cfw.py <verb> <binary>` in `cfw_install*.sh`,
// `cfw-kit/` and `scripts/patch_hv_vmm_userland.sh`. The verb names, their
// positional arguments and their flags are exactly the Python's — `cfw.py`
// gives only `patch-watchdogd` a `--dry-run`, so only that one has one here.
//
// RE-ATTESTATION. Each library type decides for itself whether to recompute the
// CodeDirectory slot hash of the page it dirties, and the settings below are
// chosen so the bytes these verbs write equal the bytes the Python writes:
//
//   * seputil and mobileactivationd re-attest by default, which the Python does
//     not do — `reattest: false` / `resign: false` restores parity.
//   * launchd_cache_loader, launchd (jetsam) and diskimagesiod default to off,
//     matching their Python. Passed explicitly anyway, so the choice is visible
//     at the call site rather than inherited from a default that could move.
//   * watchdogd has no switch, and needs none: `cfw_patch_watchdogd.py` calls
//     `cfw_macho_codesign.reattest_modified_offsets` itself, so both sides
//     re-attest and both write the same file.
//
// Nothing is lost by turning it off: every shipped caller runs `ldid_sign` over
// the binary on the next line, which rebuilds the signature whole.
//
// STDOUT. Each library type already prints its own progress, so — as with
// `patch-build-version` and friends in VPhoneCustomFirmwarePatchCommand.swift — these commands
// print nothing of their own. The Python writes every line to stdout, so the
// log closure is `print` even for the two types whose default is stderr.
//
// IDEMPOTENCE. The Swift recognises its own output and reports "already
// patched" without writing; several of the Pythons do not (seputil's anchor
// string is gone after the first run, the cache-loader gate is no longer a
// conditional branch) and exit 1 on a second run. That difference is
// deliberate and documented in each library type's header — a re-run over an
// already-installed volume is a normal thing for `cfw install` to do.

import ArgumentParser
import FirmwarePatcher
import Foundation
import VPhonePatchKit

/// Where these verbs send patcher progress: stdout, like the Python.
private let machOVerbLog: @Sendable (String) -> Void = { print($0) }

struct VPhoneCustomFirmwarePatchArm64eX1Command: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-arm64e-x1",
        abstract: "Lower X1 instructions in a supported standalone executable",
        discussion: """
        Supports dyld, launchd, fsck, mount, CIBarcode, SpringBoardHomePopAccessibility \
        and the standalone debug libraries, accessibility plug-ins and forking \
        programs declared in the Guest System patch set. These optional images \
        require a complete conversion. Re-attests modified code pages.
        """,
    )
    @Argument(transform: URL.init(fileURLWithPath:)) var binary: URL
    func run() throws {
        try requireUntruncatedMachO(at: binary)
        let optionalImage = FirmwareGuestSystemPatchSet.arm64eX1OptionalImages.first {
            ($0.path as NSString).lastPathComponent == binary.lastPathComponent
        }
        let identifier: String
        switch binary.lastPathComponent {
        case "dyld": identifier = FirmwareGuestSystemPatchSet.arm64eX1DyldBootstrap
        case "launchd": identifier = FirmwareGuestSystemPatchSet.arm64eX1LaunchdBootstrap
        case "fsck": identifier = FirmwareGuestSystemPatchSet.arm64eX1FsckBootstrap
        case "mount": identifier = FirmwareGuestSystemPatchSet.arm64eX1MountBootstrap
        case "SpringBoardHomePopAccessibility":
            identifier = FirmwareGuestSystemPatchSet.arm64eX1HomePopAccessibility
        case "CIBarcode": identifier = FirmwareGuestSystemPatchSet.arm64eX1CIBarcode
        default:
            guard let optionalImage else {
                throw ValidationError(
                    "X1 static lowering supports only dyld, launchd, fsck, mount, CIBarcode, "
                        + "SpringBoardHomePopAccessibility and the images declared in the Guest System patch set",
                )
            }
            identifier = optionalImage.identifier
        }
        try CustomFirmwareArm64eX1.patch(
            fileAt: binary,
            identifier: identifier,
            requireComplete: optionalImage != nil,
            log: machOVerbLog,
        )
    }
}

// MARK: - Truncation guard

/// Refuse a file whose Mach-O header promises more than the file holds.
///
/// This used to be load-bearing: `MachOParser` walked the load-command table
/// checking only that each command's 8-byte header fit, and `Data.loadLE` is a
/// `precondition`, so a header claiming a 2312-byte table in a 64-byte file
/// killed the process with SIGTRAP and exit 133 rather than raising. The parser
/// bounds every command now (`MachOParser.forEachLoadCommand`), so the trap is
/// gone either way and this is kept for the message: "truncated Mach-O — the
/// header claims 23 load command(s) in 2312 bytes, and the file is 64 bytes"
/// names the problem, where the library can only say it found no segments.
///
/// Deliberately narrow: it only looks at a native 64-bit Mach-O header and only
/// asks whether the load commands fit. Anything else — text, a fat header, a
/// 32-bit image — passes straight through, and the library's own
/// "not a 64-bit Mach-O" message is what the caller sees. Nothing the library
/// accepts today is rejected here.
private func requireUntruncatedMachO(at url: URL) throws {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return }
    defer { try? handle.close() }
    guard let header = try? handle.read(upToCount: 32), header.count == 32 else { return }

    let magic = header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self) }
    guard UInt32(littleEndian: magic) == 0xFEED_FACF else { return }

    let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? nil
    guard let fileSize = size else { return }

    let numberOfCommands = Int(
        UInt32(
            littleEndian: header.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: 16, as: UInt32.self)
            },
        ),
    )
    let sizeOfCommands = Int(
        UInt32(
            littleEndian: header.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: 20, as: UInt32.self)
            },
        ),
    )

    // A load command is 8 bytes at its smallest (cmd + cmdsize), so a header
    // claiming more commands than that much room is lying about one of the two.
    guard 32 + sizeOfCommands <= fileSize, numberOfCommands * 8 <= sizeOfCommands else {
        throw PatcherError.invalidFormat(
            "\(url.lastPathComponent) is a truncated Mach-O file: the header lists \(numberOfCommands) load commands in \(sizeOfCommands) bytes, but the file is only \(fileSize) bytes.",
        )
    }
}

// MARK: - patch-seputil

struct VPhoneCustomFirmwarePatchSeputilCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-seputil",
        abstract: "Pin seputil's gigalocker path to /AA.gl instead of the device UUID",
        discussion: """
        seputil builds the gigalocker filename from the format string
        "/%s.gl", filling %s with the device's UUID. Rewriting those two bytes
        to "AA" makes the path /mnt7/AA.gl on every guest, which is what lets
        the install ship one pre-made .gl file instead of one per device.

        The literal is found in __TEXT,__cstring and confirmed by an adr or adrp+add
        reference in __TEXT,__text that computes its address — the Python takes the
        first substring hit anywhere in the file. Both land on the same byte in
        this firmware; this one cannot land on a coincidence in the next.

        Idempotent: a binary already reading "/AA.gl" is reported and left
        alone. The Python exits 1 there, because the string it searches for is
        no longer in the file.
        """,
    )

    @Argument(help: "Path to the seputil Mach-O, patched in place", transform: URL.init(fileURLWithPath:))
    var binary: URL

    func run() throws {
        try requireUntruncatedMachO(at: binary)
        // reattest: false — the Python leaves the signature stale and
        // `cfw_install*.sh` re-signs on the next line. Parity in bytes.
        try CustomFirmwareSeputil.patch(fileAt: binary, reattest: false, log: machOVerbLog)
    }
}

// MARK: - patch-launchd-cache-loader

struct VPhoneCustomFirmwarePatchLaunchdCacheLoaderCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-launchd-cache-loader",
        abstract: "Open the launchd_unsecure_cache gate so a modified launchd.plist loads",
        discussion: """
        /usr/libexec/launchd_cache_loader refuses a launch-daemon cache it did
        not validate unless the boot arg `launchd_unsecure_cache=` is set.
        NOPping the branch that reads that boot arg takes the guest down the
        unsecure path unconditionally, which is how the injected daemons get
        loaded without a boot-args change.

        The branch is reached from the boot-arg string's adrp+add xref, and it
        is checked to actually consume the call's result and jump forward out
        of the unsecure path before anything is written. The Python NOPs the
        first conditional branch after the call, whatever it tests.

        Idempotent: a gate already holding a NOP is reported and left alone.
        The Python exits 1 there — a NOP is not one of the branches it looks
        for.
        """,
    )

    @Argument(help: "Path to the launchd_cache_loader Mach-O, patched in place", transform: URL.init(fileURLWithPath:))
    var binary: URL

    func run() throws {
        try requireUntruncatedMachO(at: binary)
        // Off by default in the library and off in the Python: the caller
        // re-signs. Spelled out so the parity choice is readable here.
        try CustomFirmwareCacheLoaderPatcher.patch(
            fileAt: binary,
            reattestsCodeSignature: false,
            log: machOVerbLog,
        )
    }
}

// MARK: - patch-mobileactivationd

struct VPhoneCustomFirmwarePatchMobileactivationdCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-mobileactivationd",
        abstract: "Force -[DeviceType should_hactivate] to return YES",
        discussion: """
        The guest has no path to Apple's activation service, so activation has
        to be answered locally. Overwriting the getter's prologue with
        `mov x0, #1 ; ret` is safe: it returns to the caller's unsigned LR
        without ever pushing a frame.

        The implementation is resolved twice — through LC_SYMTAB and through
        the ObjC metadata chain (selector -> selref -> method list -> IMP) —
        and when both resolve they must agree. The Python takes whichever
        answers first.

        Idempotent: a getter already reading `mov x0, #1 ; ret` is reported and
        the file is not rewritten, so even its mtime survives.
        """,
    )

    @Argument(help: "Path to the mobileactivationd Mach-O, patched in place", transform: URL.init(fileURLWithPath:))
    var binary: URL

    func run() throws {
        try requireUntruncatedMachO(at: binary)
        // resign: false — the Python's bytes, for the `ldid_sign` that follows.
        try CustomFirmwareMobileActivation.patch(fileAt: binary, resign: false, log: machOVerbLog)
    }
}

// MARK: - patch-launchd-jetsam

struct VPhoneCustomFirmwarePatchLaunchdJetsamCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-launchd-jetsam",
        abstract: "Bypass the jetsam panic guard in /sbin/launchd",
        discussion: """
        launchd panics when its jetsam configuration does not add up, which a
        CFW guest's rearranged daemon set reliably triggers. The conditional
        branch that guards the panic is rewritten to an unconditional `b` to
        the same target, so the function always takes its return path.

        The site is reached from the panic string's adrp+add xref, walking back
        to the conditional branch whose target is the enclosing function's
        return block.

        Idempotent: an unconditional branch into the return block already
        sitting ahead of every conditional one means a previous run did the
        work, and nothing is written. Neither implementation would otherwise
        pick the same site twice.
        """,
    )

    @Argument(help: "Path to the /sbin/launchd Mach-O, patched in place", transform: URL.init(fileURLWithPath:))
    var binary: URL

    func run() throws {
        try requireUntruncatedMachO(at: binary)
        // Off in the library and off in the Python: cfw_install_{dev,jb,exp}.sh
        // and cfw-kit/jb/install.sh all run ldid over the result.
        try CustomFirmwareJetsamPatcher.patch(fileAt: binary, reattest: false, log: machOVerbLog)
    }
}

// MARK: - patch-visionos-frame-pacing

struct VPhoneCustomFirmwarePatchVisionOSFramePacingCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-visionos-frame-pacing",
        abstract: "Correct V201 late-vsync rounding while preserving its native display clock",
        shouldDisplay: false,
    )

    @Argument(help: "Path to the reviewed visionOS wakeboardd Mach-O", transform: URL.init(fileURLWithPath:))
    var binary: URL

    @Flag(name: .customLong("dry-run"), help: "Validate without writing")
    var dryRun = false

    func run() throws {
        try requireUntruncatedMachO(at: binary)
        try CustomFirmwareVisionOSFramePacing.patch(at: binary, dryRun: dryRun, log: machOVerbLog)
    }
}

// MARK: - patch-visionos-migration-progress

struct VPhoneCustomFirmwarePatchVisionOSMigrationProgressCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-visionos-migration-progress",
        abstract: "Run visionOS migration without allocating its Metal progress window",
        shouldDisplay: false,
    )

    @Argument(help: "Path to the reviewed visionOS datamigrator Mach-O", transform: URL.init(fileURLWithPath:))
    var binary: URL

    @Flag(name: .customLong("dry-run"), help: "Validate without writing")
    var dryRun = false

    func run() throws {
        try requireUntruncatedMachO(at: binary)
        try CustomFirmwareVisionOSMigrationProgress.patch(at: binary, dryRun: dryRun, log: machOVerbLog)
    }
}

// MARK: - patch-bluetoothd-hci-transport

struct VPhoneCustomFirmwarePatchBluetoothdHCITransportCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-bluetoothd-hci-transport",
        abstract: "Make bluetoothd's virtual-machine branch construct chipset 0 for the raw-HCI transport",
        shouldDisplay: false,
    )

    @Argument(help: "Path to the guest bluetoothd Mach-O", transform: URL.init(fileURLWithPath:))
    var binary: URL

    @Flag(name: .customLong("dry-run"), help: "Validate without writing")
    var dryRun = false

    func run() throws {
        try requireUntruncatedMachO(at: binary)
        let report = try CustomFirmwareBluetoothHCITransport.patch(at: binary, dryRun: dryRun, log: { print($0) })
        if report.outcome == .absent {
            print("  [.] bluetoothd: no virtual-machine chipset construction; unchanged")
        }
    }
}

// MARK: - patch-watchdogd

struct VPhoneCustomFirmwarePatchWatchdogdCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-watchdogd",
        abstract: "Stop watchdogd caching kern.hv_vmm_present as true",
        discussion: """
        watchdogd reads `kern.hv_vmm_present` through sysctlbyname and caches
        the answer in a __DATA global. On the EXP variant the kernel already
        lies about that sysctl, but watchdogd's cached copy is written from the
        call's success path, so the NOP here plus a forced `mov wN, #1` leaves
        the cache reading "not a VM" whatever the call returns.

        Each site is confirmed five ways — the literal, its adrp+add, the
        `bl _sysctlbyname`, Capstone's decoded condition code on the gate, and
        a `strb` into a __DATA-segment global — before a byte moves.

        Exits 0 whether it patched or found every site already patched, which
        is what `scripts/patch_hv_vmm_userland.sh` expects; only an
        unparseable binary or a missing anchor is fatal. Unlike the other five
        verbs this one re-attests the pages it dirties, because its Python does
        too.
        """,
    )

    @Argument(help: "Path to the watchdogd Mach-O, patched in place", transform: URL.init(fileURLWithPath:))
    var binary: URL

    @Flag(name: .customLong("dry-run"), help: "Report the sites found and exit without writing")
    var dryRun = false

    func run() throws {
        try requireUntruncatedMachO(at: binary)
        try CustomFirmwareWatchDog.patch(at: binary, dryRun: dryRun, log: machOVerbLog)
    }
}

// MARK: - patch-diskimagesiod

struct VPhoneCustomFirmwarePatchDiskimagesiodCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-diskimagesiod",
        abstract: "Force -[DIDiskArb isMountCompleteWithExpectedCount:diskTracker:] to return YES",
        discussion: """
        MobileStorageMounter waits for a disk-arbitration mount count the guest
        never reaches, and blocks boot until it times out. Returning YES from
        the completion check lets the mount finish.

        The same two-anchor resolution as patch-mobileactivationd: LC_SYMTAB
        first, then the ObjC metadata chain, with the prologue overwritten by
        `mov x0, #1 ; ret`.

        Idempotent: a prologue already reading `mov x0, #1 ; ret` is reported
        and the file is left byte-for-byte alone.
        """,
    )

    @Argument(help: "Path to the diskimagesiod Mach-O, patched in place", transform: URL.init(fileURLWithPath:))
    var binary: URL

    func run() throws {
        try requireUntruncatedMachO(at: binary)
        // Off in the library and off in the Python: cfw_install.sh re-signs
        // with the extracted com.apple.diskimagesiod entitlements right after.
        try CustomFirmwareDiskImage.patch(fileAt: binary, reattest: false, log: machOVerbLog)
    }
}

// MARK: - patch-virtualaudio-mute

struct VPhoneCustomFirmwarePatchVirtualAudioMuteCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-virtualaudio-mute",
        abstract: "Keep VirtualAudio's mute-set CAException from abandoning the speaker route",
        discussion: """
        Establishing a speaker route asks the HAL device itself to unmute;
        iOS's HAL server rejects a device-level mute on a plugin device with
        'what' without ever forwarding the selector to the driver, and
        VirtualAudio's set wrapper answers the failure by throwing a
        CAException out of the callback. RoutingManager catches it and
        abandons the route — the aggregate is left on Null_Device and the
        guest is silent, the missing boot charge chime included.

        The throw block's first instruction — the `mov w0, #<size>` sizing
        the exception — is replaced with a branch to the wrapper's own
        epilogue, so the failed set logs its diagnostics and returns; the
        callers ignore the return value and the route proceeds. Anchored on
        the mute-set log string, with the site discriminated by the
        "Unable to set property data." EXCEPTION log directly above the
        throw — iOS 27's wrapper holds a second, unrelated CAException that
        the window rules out. The epilogue is the wrapper's single `retab`
        (`retabsppc` on an X1 userland) walked back to its entry. No address
        is literal.

        Idempotent: a site already holding the branch is reported and left
        alone, byte for byte.
        """,
    )

    @Argument(help: "Path to the VirtualAudio plugin Mach-O, patched in place", transform: URL.init(fileURLWithPath:))
    var binary: URL

    @Flag(name: .customLong("dry-run"), help: "Report the site and write nothing")
    var dryRun = false

    func run() throws {
        try requireUntruncatedMachO(at: binary)
        // reattest: false — the caller re-signs.
        try CustomFirmwareVirtualAudio.patchMuteSet(
            fileAt: binary,
            reattest: false,
            dryRun: dryRun,
            log: machOVerbLog,
        )
    }
}

// MARK: - patch-virtualaudio-sp-gate

struct VPhoneCustomFirmwarePatchVirtualAudioSPGateCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-virtualaudio-sp-gate",
        abstract: "Keep VirtualAudio's speaker-protection gate from declining a finished route",
        discussion: """
        With the speaker-route throws quieted, the ringtone ('crnp') route
        change still builds its whole route — virtual stream, DSP chain,
        format match — and then declines it at the last step, because the
        route's device list calls for HAL Speaker Protection, a capability
        only a physical codec reports and whose query never leaves
        VirtualAudio. The decline drops the vdef's output stream onto
        Null_Device: every "playing" signature is genuine and nothing is
        audible, volume included.

        The gate's branch is left alone; what changes is the log block it
        jumps to, whose opening instruction — the `mov w0, #<size>` sizing
        the os_log — becomes a branch back to the gate's own fall-through,
        so a taken gate lands on the success path the handler already built.
        That path never reads the verdict the gate tested, on either
        supported build, and the block is reached only by the gate's jump —
        the instruction above it is an unconditional branch, checked before
        anything is written. The site is anchored on the decline's log
        format and named by the handler's own source file: the same message
        serves three routing handlers, ours among them by that file string
        alone. No address is literal.

        The handler for routes that play and record ('cpar', what a
        recording app asks for) holds the same gate in the same shape and
        declines the same way once the guest has a microphone port, so it
        is opened too, as a second site of the same patch.

        Idempotent: a site already holding the branch is reported and left
        alone, byte for byte.
        """,
    )

    @Argument(help: "Path to the VirtualAudio plugin Mach-O, patched in place", transform: URL.init(fileURLWithPath:))
    var binary: URL

    @Flag(name: .customLong("dry-run"), help: "Report the site and write nothing")
    var dryRun = false

    func run() throws {
        try requireUntruncatedMachO(at: binary)
        // reattest: false — the caller re-signs.
        for handler in CustomFirmwareVirtualAudio.SPGateHandler.allCases {
            try CustomFirmwareVirtualAudio.patchSpeakerProtectionGate(
                fileAt: binary,
                handler: handler,
                reattest: false,
                dryRun: dryRun,
                log: machOVerbLog,
            )
        }
    }
}

// MARK: - patch-virtualaudio-volume-gate

struct VPhoneCustomFirmwarePatchVirtualAudioVolumeGateCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-virtualaudio-volume-gate",
        abstract: "Keep VirtualAudio's volume-mode precondition from declining a finished route",
        discussion: """
        One step after the speaker-protection gate, the same route handler
        demands the route's software-volume mode be the packed (present,
        kHardwareOnlyReadOnly) pair its routing database calls for. A device
        whose software volume runs any other mode — the virtio plugin's
        reports SoftwareHardwareMix — fails the test, and the handler throws
        a std::logic_error that unwinds into RoutingManager: the route is
        failed and the session torn down onto Null_Device, silent with the
        volume dead, after its DSP chain, virtual stream and IOProc were
        already built on the virtio aggregate.

        The comparison is left alone; what changes is the decline's log
        block, whose opening instruction — the `mov w0, #<size>` sizing the
        os_log — becomes a branch back to the comparison's own fall-through,
        so a failed precondition lands on the success path the handler
        already built. That path never reads the value the comparison
        tested, on either supported build, and the block is reached only by
        the comparison's jump — the instruction above it is an
        unconditional branch, checked before anything is written. The site
        is anchored on the handler its speaker-protection sibling targets,
        and picked out among the handler's three PRECONDITION FAILURE
        declines by the comparison itself: the only one that masks a
        lookup's return with the 33-bit volume-mode packing mask and
        compares it against the expected pair. No address is literal.

        Idempotent: a site already holding the branch is reported and left
        alone, byte for byte.
        """,
    )

    @Argument(help: "Path to the VirtualAudio plugin Mach-O, patched in place", transform: URL.init(fileURLWithPath:))
    var binary: URL

    @Flag(name: .customLong("dry-run"), help: "Report the site and write nothing")
    var dryRun = false

    func run() throws {
        try requireUntruncatedMachO(at: binary)
        // reattest: false — the caller re-signs.
        try CustomFirmwareVirtualAudio.patchVolumeModePrecondition(
            fileAt: binary,
            reattest: false,
            dryRun: dryRun,
            log: machOVerbLog,
        )
    }
}

// MARK: - patch-virtualaudio-device-state-null-gate

struct VPhoneCustomFirmwarePatchVirtualAudioDeviceStateNullGateCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-virtualaudio-device-state-null-gate",
        abstract: "Make VirtualAudio's device-state updates wait for the DeviceStateManager singleton",
        discussion: """
        Publishing the speaker route wakes VirtualAudio_Device's update,
        which pushes the route's state at DeviceStateManager twice, each
        push behind its own capability gate. On a guest with no haptic
        hardware deferred initialization never constructs the manager —
        no "Ending Deferred Initialization" is ever logged and no thread
        is parked inside it; it exits early — so TheInstance() returns
        null forever, and a push that arrives while the gates answer true
        dereferences it: audiomxd dies, at any time from seconds to
        minutes into its life.

        The patch makes each update wait for the manager to exist: the
        gate-check call above each `cbz w0, <skip>` is redirected to
        TheInstance itself, so the branch the function already carries —
        the one that skips the update when its check answers false — now
        tests the singleton. Null manager: the update is skipped through
        the function's own path, exactly as on any build whose gates
        answer false. Manager present: the fall-through re-calls
        TheInstance and the whole update — the save, the dereference,
        the lock, the push — runs untouched, as designed. Nothing is
        removed; the update happens whenever there is a manager to
        receive it.

        The sites are anchored on the singleton's own diagnostic string
        ("TheInstance() called before SetInstance()"), whose reference
        lives inside the accessor; every direct call to it is filtered to
        the gated shape both updates share — the gate-check call, its
        `cbz w0` skipping forward past the update, the singleton's return
        moved aside, and that return dereferenced unchecked. Exactly two
        callers carry the shape; both gate-check calls are redirected. No
        address is literal.

        Applies only to an arm64e.x1 plugin (cpusubtype 12 — iOS 27.1's
        iPhone19,4). Every other build is reported and left
        byte-identical, and the verb still exits 0: the install shares
        one staged copy between all five VirtualAudio patches, and the
        earlier builds are meant to keep their bytes.

        Idempotent: a gate slot already calling TheInstance is reported
        and left alone, byte for byte.
        """,
    )

    @Argument(help: "Path to the VirtualAudio plugin Mach-O, patched in place", transform: URL.init(fileURLWithPath:))
    var binary: URL

    @Flag(name: .customLong("dry-run"), help: "Report the sites and write nothing")
    var dryRun = false

    func run() throws {
        try requireUntruncatedMachO(at: binary)
        // reattest: false — the caller re-signs.
        try CustomFirmwareVirtualAudio.patchDeviceStateNullGate(
            fileAt: binary,
            reattest: false,
            dryRun: dryRun,
            log: machOVerbLog,
        )
    }
}

// MARK: - patch-virtualaudio
// MARK: - patch-virtualaudio

struct VPhoneCustomFirmwarePatchVirtualAudioCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-virtualaudio",
        abstract: "Keep VirtualAudio's \"No default VAD present\" exception from aborting audiomxd",
        discussion: """
        VirtualAudio answers a missing default VAD while applying a speaker
        route with a C++ exception, from inside an AudioServerPlugIn property
        callback — a C boundary the exception cannot cross, so audiomxd
        terminates. With the virtio sound device publishing the guest's only
        speaker port, every serialized route push lands on that throw, and the
        saved state replays it into every launch: a crash loop.

        The throw block's first instruction — the `mov w0, #<size>` sizing the
        exception — is replaced with a branch to the function's own epilogue,
        so a missing default VAD applies nothing and returns. The site is
        anchored on the exception's message string, referenced by both the
        diagnostic log and the runtime_error constructor; the epilogue is
        located and shape-checked as the stack-guarded pop run after the
        throw. No address is literal.

        Idempotent: a site already holding the branch is reported and left
        alone, byte for byte.
        """,
    )

    @Argument(help: "Path to the VirtualAudio plugin Mach-O, patched in place", transform: URL.init(fileURLWithPath:))
    var binary: URL

    @Flag(name: .customLong("dry-run"), help: "Report the site and write nothing")
    var dryRun = false

    func run() throws {
        try requireUntruncatedMachO(at: binary)
        // reattest: false — the caller re-signs.
        try CustomFirmwareVirtualAudio.patch(
            fileAt: binary,
            reattest: false,
            dryRun: dryRun,
            log: machOVerbLog,
        )
    }
}

// MARK: - patch-paravirt-gpu-index-offset

struct VPhoneCustomFirmwarePatchParavirtGPUIndexOffsetCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-paravirt-gpu-index-offset",
        abstract: "Send every indexed draw from the paravirtual GPU driver with 64-bit offsets",
        discussion: """
        The cloudOS 26.4 AppleParavirtGPUMetalIOGPUFamily picks a compact
        drawIndexedPrimitives command when indexBufferOffset fits in 16 bits,
        then stores the index buffer's heap offset plus indexBufferOffset in
        that 16-bit field. An index buffer 64 KiB or more into an MTLHeap is
        read from the wrong address, and meshes draw with another mesh's
        indices. Each selecting cbz/cbnz becomes a b to the full command.

        Each site is found by the compact command's mov w2/mov w3 setup, which
        is unique in __text, and the branch must lead to the full command's
        setup. Nothing is written unless all four resolve.

        Idempotent: a site already branching to the full command is reported
        and the file is not rewritten.
        """,
    )

    @Argument(help: "Path to the AppleParavirtGPUMetalIOGPUFamily Mach-O, patched in place", transform: URL.init(fileURLWithPath:))
    var binary: URL

    func run() throws {
        try requireUntruncatedMachO(at: binary)
        // No re-attestation: the caller re-signs.
        try CustomFirmwareParavirtGPUIndexOffset.patch(fileAt: binary, log: machOVerbLog)
    }
}

// MARK: - patch-paravirt-gpu-primitive-restart

struct VPhoneCustomFirmwarePatchParavirtGPUPrimitiveRestartCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-paravirt-gpu-primitive-restart",
        abstract: "Stop the paravirtual GPU driver sending the primitive restart override",
        discussion: """
        OpenGL ES calls setPrimitiveRestartEnabled:index: with the restart
        index itself, 0xffffffff. The cloudOS 26.4 driver sends it as command
        0x91, and the host checks the index against maxViewportCount, throws,
        and fails the command buffer. The serialiser method's pacibsp becomes
        ret, so the command is never sent and Metal's own restart behaviour
        applies.

        The method is found from the command's mov w2/mov w3 setup, which is
        unique in __text. Idempotent: a method that already returns at entry is
        reported and the file is not rewritten.
        """,
    )

    @Argument(help: "Path to the AppleParavirtGPUMetalIOGPUFamily Mach-O, patched in place", transform: URL.init(fileURLWithPath:))
    var binary: URL

    func run() throws {
        try requireUntruncatedMachO(at: binary)
        // No re-attestation: the caller re-signs.
        try CustomFirmwareParavirtGPUPrimitiveRestart.patch(fileAt: binary, log: machOVerbLog)
    }
}

// MARK: - patch-paravirt-gpu-compiler-cache

struct VPhoneCustomFirmwarePatchParavirtGPUCompilerCacheCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-paravirt-gpu-compiler-cache",
        abstract: "Version the paravirtual GPU shader cache with its compiler plugin",
        discussion: """
        The cloudOS 26.4 driver hashes a fixed compiler identity into its shader-cache
        namespace. Replace its two eight-byte identity inputs with a SHA-256-derived
        identity of the compiler plugin that will be loaded in the guest. A plugin
        update then recompiles shaders without deleting existing caches.

        The setupCompiler SHA256_Update call flow locates both inputs. Instructions
        are unchanged. Reapplying the same plugin identity leaves the file unchanged.
        The caller must re-sign the driver after patching.
        """,
    )

    @Argument(help: "Path to the AppleParavirtGPUMetalIOGPUFamily Mach-O, patched in place", transform: URL.init(fileURLWithPath:))
    var binary: URL

    @Option(name: .customLong("compiler-plugin"), help: "Path to the compiler plugin installed alongside the driver", transform: URL.init(fileURLWithPath:))
    var compilerPlugin: URL

    func run() throws {
        try requireUntruncatedMachO(at: binary)
        try CustomFirmwareParavirtGPUCompilerCache.patch(
            fileAt: binary, compilerPluginAt: compilerPlugin, log: machOVerbLog,
        )
    }
}

enum VPhoneCustomFirmwareMachOVerbs {
    /// Registered into `vphone-cli cfw` by `VPhoneCustomFirmwareCommand`.
    ///
    /// Ordered as `cfw.py`'s dispatch table lists them, so `--help` and the
    /// Python's usage block read in the same order.
    static var all: [ParsableCommand.Type] {
        [
            VPhoneCustomFirmwarePatchSettingsRootRowsCommand.self,
            VPhoneCustomFirmwarePatchSeputilCommand.self,
            VPhoneCustomFirmwarePatchLaunchdCacheLoaderCommand.self,
            VPhoneCustomFirmwarePatchMobileactivationdCommand.self,
            VPhoneCustomFirmwarePatchLaunchdJetsamCommand.self,
            VPhoneCustomFirmwarePatchArm64eX1Command.self,
            VPhoneCustomFirmwareAuditArm64eX1Command.self,
            VPhoneCustomFirmwarePatchWatchdogdCommand.self,
            VPhoneCustomFirmwarePatchVisionOSFramePacingCommand.self,
            VPhoneCustomFirmwarePatchVisionOSMigrationProgressCommand.self,
            VPhoneCustomFirmwarePatchBluetoothdHCITransportCommand.self,
            VPhoneCustomFirmwarePatchDiskimagesiodCommand.self,
            VPhoneCustomFirmwarePatchRemotePairingCommand.self,
            VPhoneCustomFirmwarePatchVirtualAudioCommand.self,
            VPhoneCustomFirmwarePatchVirtualAudioMuteCommand.self,
            VPhoneCustomFirmwarePatchVirtualAudioSPGateCommand.self,
            VPhoneCustomFirmwarePatchVirtualAudioVolumeGateCommand.self,
            VPhoneCustomFirmwarePatchVirtualAudioDeviceStateNullGateCommand.self,
            VPhoneCustomFirmwarePatchParavirtGPUIndexOffsetCommand.self,
            VPhoneCustomFirmwarePatchParavirtGPUPrimitiveRestartCommand.self,
            VPhoneCustomFirmwarePatchParavirtGPUCompilerCacheCommand.self,
        ]
    }
}

struct VPhoneCustomFirmwarePatchRemotePairingCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-remotepairingdeviced",
        abstract: "Allow local pairing control and tunnel connections",
    )

    @Argument(help: "Path to the remotepairingdeviced Mach-O, patched in place", transform: URL.init(fileURLWithPath:))
    var binary: URL

    @Flag(name: .customLong("dry-run"), help: "Report the sites without changing the file")
    var dryRun = false

    func run() throws {
        try requireUntruncatedMachO(at: binary)
        try CustomFirmwareRemotePairing.patch(fileAt: binary, dryRun: dryRun)
    }
}
