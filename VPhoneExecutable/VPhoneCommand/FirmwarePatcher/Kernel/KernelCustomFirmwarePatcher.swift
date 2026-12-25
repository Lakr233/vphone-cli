// KernelCustomFirmwarePatcher.swift — CFW kernel patcher orchestrator.
//
// Historical note: derived from the legacy Python firmware patcher during the Swift migration.

import Foundation
import VPhonePatchKit

/// CFW kernel patcher across 3 groups. Variant- and feature-gated methods can
/// change the emitted record count: patches for a userland of another release than
/// the kernel's follow from comparing the two (`guest`), and the Frida Stalker
/// relaxations from `applyFrida`, which the pipeline sets from the plan — the
/// `com.vphone.patchset.kernel.frida` patches, off in `standard`.
///
/// Group A: Core gate-bypass methods
/// Group B: Pattern/string anchored methods
/// Group C: Shellcode/trampoline heavy methods
public final class KernelCustomFirmwarePatcher: KernelCustomFirmwarePatcherBase, BufferedPatcher {
    public let component = "kernelcache_cfw"

    /// What the kernel the guest's userland was built for offers it, read from that
    /// kernel. A patch that makes one release's kernel suit another's userland is
    /// written when a value differs from this kernel's in the way it repairs, and
    /// is reported as not needed or in place otherwise (`KernelGuestNeeds`).
    ///
    /// Nil leaves those patches out and reports nothing about them, so a patcher
    /// built directly writes what the reference records were taken from.
    public var guest: KernelUserlandInterface?

    /// The patches that cannot be decided without `guest`.
    static let patchesForGuest: Set<String> = [
        FirmwareKernelCustomFirmwarePatchSet.sharedRegionSize,
        FirmwareKernelCustomFirmwarePatchSet.image4Cryptex1VMA2,
        FirmwareKernelCustomFirmwarePatchSet.virtioANEChunking,
        FirmwarePatchSetCatalog.paravirtUserClientsPatch,
        FirmwareKernelCustomFirmwarePatchSet.tvTPROPagers,
        "kernel-boot-iouc_sandbox_gate",
        "kernel-boot-di2",
        "kernel-boot-fpfs_scoped_open",
        "kernel-boot-container_manager_upcall_force_success",
        "kernel-boot-iomfb_swapend",
    ]

    /// `guest` beside the same values of the kernel in the buffer.
    private(set) var needs: KernelGuestNeeds?

    /// Opt-in Frida Stalker kernel relaxations. Set from the plan: `standard` blocks
    /// them, a per-VM checkmark turns each on. Baseline CFW/EXP firmware is
    /// byte-identical when false.
    public var applyFrida = false

    /// ProMotion, the 120 Hz display timing. Set from the plan, and `standard`
    /// turns it on; a VM that blocks it keeps the host's 60 Hz mode. False here so
    /// a patcher built directly writes what the reference records were taken from.
    public var applyProMotion = false

    /// Opt-in plain-arm64 tvOS shared-cache compatibility; off by default.
    public var applyTVTPROPagers = false

    /// Paravirtual GPU binary version 252 (Task3). Set from the plan; `standard`
    /// enables it. False here so direct patchers preserve the reference corpus.
    public var applyParavirtTask3 = false

    /// The paravirtual GPU's OpenGL ES renderer. Set from the plan; `standard`
    /// enables it. False here so direct patchers preserve the reference corpus.
    public var applyParavirtGLES = false

    /// VirtIO memory balloon 16 KiB page-ratio fix and non-zeroing page allocation.
    /// Set from the plan; `standard` enables it. False here so direct patchers
    /// preserve the reference corpus.
    public var applyVirtioBalloon = false

    public func findAll() throws -> [PatchRecord] {
        parseMachO()
        buildADRPIndex()
        buildBLIndex()
        buildSymbolTable()
        findPanic()
        compareWithGuest()

        // Only a plain-arm64 userland has the dyld this is for.
        if applyTVTPROPagers, let guest, !guest.isPlainARM64 {
            patchesNotNeeded[FirmwareKernelCustomFirmwarePatchSet.tvTPROPagers] = "the guest's userland is arm64e"
        } else if applyTVTPROPagers {
            guard patchTVTPROPagers() else {
                throw NSError(domain: "FirmwarePatcher.TVTPROPagers", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot validate sprr_tpro_pagers tunable; kernel unchanged by this operation"])
            }
        }

        // Group A
        patchAmfiCdhashInTrustcache()
        patchTaskConversionEvalInternal()
        patchSandboxHooksExtended()
        patchIoucFailedMacf()

        patchIoucSandboxForGuest()
        // Emulate the scalar instructions a newer userland carries and the host's CPU
        // may lack.
        try patchCSSC()
        try patchForGuestBeforeGroupB()
        // Accept the fifth scalar an iOS 26.6-or-newer userland unlocks the keybag with.
        patchAksUnlockBagCount5()

        // Group B
        patchProcSecurityPolicy()
        patchProcPidinfo()
        patchConvertPortToMap()
        patchIoSecureBsdRoot()
        patchLoadDylinker()
        patchMacMount()
        patchNvramVerifyPermission()
        patchSharedRegionMap()
        patchSpawnValidatePersona()
        patchTaskForPid()
        patchThidShouldCrash()
        patchVmFaultEnterPrepare()
        patchVmMapProtect()

        // Opt-in Frida support, from the kernel.frida patch set: existing-thread
        // follow (thread_set_state), repeated VM_PROT_COPY overwrite
        // (vm_map_delete), spawn (TPRO), syscall-filtered targets, and fork
        // after instrumentation (the child of an entitled parent keeps its
        // permission to run rewritten code). The gate writes each only when its
        // own identifier is selected.
        if applyFrida {
            patchThreadSetStateEntitlementFlag()
            patchThreadSetStateClauses()
            patchVmMapDeleteImmutableCode()
            patchTproOff()
            patchSyscallFilterOff()
            patchForkInheritInvalidCode()
        }

        // The paravirtual display advertises 120 Hz instead of the host's
        // fixed 60 Hz mode, unless the VM blocked it.
        if applyProMotion {
            patchParavirtDisplayRefreshRate()
        }

        // Negotiate Task3 and identify the executable before registration.
        if applyParavirtTask3 {
            patchParavirtTask3Version()
        }

        // Name the GLES renderer in the paravirtual GPU's personality.
        if applyParavirtGLES {
            patchParavirtGLESRenderer()
        }

        // Fix AppleVirtIOBalloonMemory's 4K/16K page ratio and skip zero-filling
        // balloon pages so boot-time RAM ceiling reservations stay unfaulted.
        if applyVirtioBalloon {
            guard patchVirtioBalloon() else {
                throw NSError(domain: "FirmwarePatcher.VirtioBalloon", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Cannot resolve the complete VirtIO memory balloon patch; kernel was not installed",
                ])
            }
        }

        // Group C
        patchCredLabelUpdateExecve()
        patchHookCredLabelUpdateExecve()
        patchKcall10()

        // AMFI's exec hooks reject a userland newer than the kernel (its binaries'
        // validation category): ip_mac_return != 0, and the core daemons die at exec.
        patchExecSecurityPolicyKill()
        patchForGuestAfterGroupC()

        return patches
    }

    // MARK: - Patches for the Guest's Userland

    /// Read this kernel's side of `KernelGuestNeeds`.
    func compareWithGuest() {
        needs = guest.map { KernelGuestNeeds(kernel: readUserlandInterface(), guest: $0) }
        if let needs {
            log("[*] this kernel:        \(needs.kernel)")
            log("[*] the guest's kernel: \(needs.guest)")
        }
    }

    /// Whether to look for the site of `identifier`. A patch the facts rule out is
    /// reported with the fact; one they cannot decide counts as missed.
    private func wants(_ identifier: String, _ need: KernelGuestNeed) -> Bool {
        guard gate.isEnabled(identifier) else { return false }
        switch need {
        case .needed:
            return true
        case .inPlace:
            patchesInPlace.insert(identifier)
        case let .notNeeded(fact):
            patchesNotNeeded[identifier] = fact
        case let .unread(value):
            log("  [-] \(identifier): cannot read \(value)")
        }
        return false
    }

    static let wideUserClientGate = "kernel-boot-iouc_sandbox_gate"

    /// One sandbox gate, two ways through it. The display clients that send the wider
    /// frame were denied their display, surface and HID user clients there, and the
    /// display stayed black. Which of the denials it was is not known, so the gate is
    /// open for them. The others need no more than the paravirtual devices.
    func patchIoucSandboxForGuest() {
        guard let needs else { return }
        let wide = Self.wideUserClientGate
        let narrow = FirmwarePatchSetCatalog.paravirtUserClientsPatch
        guard let wider = needs.clientsSendWiderFrame else {
            for identifier in [wide, narrow] {
                _ = wants(identifier, .unread("the frame size of the guest's own kernel"))
            }
            return
        }
        if wider, gate.isEnabled(wide) {
            patchIoucFailedSandbox()
            _ = wants(narrow, .notNeeded("\(wide) opens the same gate for every user client"))
        } else {
            if gate.isEnabled(narrow) {
                patchParavirtUserClientsNarrow()
            }
            _ = wants(wide, .notNeeded("the guest's display clients open their devices without it"))
        }
    }

    func patchForGuestBeforeGroupB() throws {
        guard let needs else { return }
        try patchX1ExceptionPort()
        // The pipeline turns this one off for a guest whose userland is not ARM64E_X1.
        // Without the whole of it such a guest cannot start launchd.
        if gate.isEnabled("kernel-boot-arm64e_x1"), !patchArm64eX1Admission() {
            throw PatcherError.invalidFormat("cannot validate required ARM64E_X1 kernel admission")
        }
        if wants("kernel-boot-di2", needs.diskImages) {
            patchDiskImages2ClientAbi()
        }
        if wants(FirmwareKernelCustomFirmwarePatchSet.sharedRegionSize, needs.sharedRegionSize) {
            patchSharedRegionSize()
        }
    }

    func patchForGuestAfterGroupC() {
        guard let needs else { return }
        if wants(FirmwareKernelCustomFirmwarePatchSet.virtioANEChunking, virtioANEChunkingNeed(needs)) {
            patchVirtIOANEChunkingIOS27()
        }
        if wants(FirmwareKernelCustomFirmwarePatchSet.image4Cryptex1VMA2, needs.mobileAssetTag) {
            patchImage4Cryptex1MobileAssetFourCC()
        }
        if wants("kernel-boot-fpfs_scoped_open", needs.fileProvider) {
            patchFpfsScopedVnodeOpen()
        }
        if wants("kernel-boot-container_manager_upcall_force_success", needs.containerManager) {
            patchContainerManagerUpcall()
        }
        if wants("kernel-boot-iomfb_swapend", needs.frameSize) {
            patchIomfbSwapEndVariableSize()
            patchIomfbSwapEndHandlerSize()
        }
    }

    /// The size of a chunk request is in the guest's framework and in the driver, in
    /// no kernel of a device, which has another Neural Engine driver. It grew in the
    /// release that grew the frame, so that decides.
    private func virtioANEChunkingNeed(_ needs: KernelGuestNeeds) -> KernelGuestNeed {
        // Named by the driver's code. The device's name is also in other parts of a
        // kernel that has no such driver.
        guard !findExactCStringOffsets("chunkSequence").isEmpty else {
            return .notNeeded("this kernel has no VirtIO Neural Engine driver")
        }
        return switch needs.clientsSendWiderFrame {
        case true?: .needed
        case false?: .notNeeded("the guest sends chunk requests of the size the driver takes")
        case nil: .unread("the frame size of the guest's own kernel")
        }
    }

    public func apply() throws -> Int {
        // `emit()` already wrote every record through to `buffer.data`.
        let records = try (patches.isEmpty ? findAll() : patches)
        return records.count
    }
}
