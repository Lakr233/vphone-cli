// FirmwareKernelCustomFirmwarePatchSet.swift — Manifest for the custom-firmware kernel patches.
//
// The patches that make the guest a usable phone rather than a research VM
// that merely boots: an admitted trust cache, a writable root, task ports, and the
// syscall surface `vphoned` and the package manager need.
//
// No entry is tied to a release. The guest runs the userland of one release on the
// kernel of another, and which of these patches that takes is read from the two
// kernels — the one being patched and the one Apple built for that userland —
// when the kernel is patched (KernelGuestNeeds). A patch that a pairing has no use
// for is then reported as not needed or in place, with the value that says so.

import Foundation
import VPhonePatchKit

public enum FirmwareKernelCustomFirmwarePatchSet {
    public static let identifier = "com.vphone.patchset.kernel.cfw"

    public static let tvTPROPagers = "kernel-exp-tv_tpro_pagers"
    public static let cssc = "kernel-boot-cssc_emulation"
    public static let x1ExceptionPort = "kernel-boot-x1_exception_port"
    public static let image4Cryptex1VMA2 = "kernel-cfw-image4_cryptex1_vma2"
    public static let virtioANEChunking = "kernel-cfw-virtio_ane_chunking"
    public static let sharedRegionSize = "kernel-boot-shared_region_size"

    public static let manifest = VPhonePatchSetManifest(
        identifier: identifier,
        name: "Kernel Custom Firmware",
        summary: "Trust cache admission, writable root, task ports and the guest's extra syscall surface",
        patches: [
            VPhonePatchDeclaration(
                identifier: tvTPROPagers,
                title: "TV TPRO pager compatibility",
                summary: "Defaults sprr_tpro_pagers to zero so plain-arm64 tvOS dyld can make DATA_CONST writable. Pair with the TV dyld TPRO patch.",
                target: .firmware(.kernelcache),
            ),

            // MARK: Trust Cache and Code Signing

            VPhonePatchDeclaration(
                identifier: "kernel-boot-amfi_trustcache",
                title: "AMFI trust cache",
                summary: "Admits the guest's own trust cache so unsigned binaries run.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-boot-cred_label_update_execve",
                title: "Credential label on execve",
                summary: "Grants the platform label to every binary the guest executes.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-boot-hook_cred_label",
                title: "Credential label hook",
                summary: "Retargets the MACF credential hook to the patched handler.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-boot-load_dylinker",
                title: "Dynamic linker policy",
                summary: "Lets a binary name a dynamic linker outside the sealed image.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),

            // MARK: Task and Process

            VPhonePatchDeclaration(
                identifier: "kernel-boot-task_conversion_eval",
                title: "Task conversion evaluation",
                summary: "Allows converting a task port the caller would not normally get.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-cfw-task_for_pid",
                title: "task_for_pid",
                summary: "Lets task_for_pid return a port for any process.",
                target: .firmware(.kernelcache),
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-boot-port_to_map",
                title: "Port to map conversion",
                summary: "Skips the panic when a port is converted to a vm_map.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-cfw-proc_pidinfo",
                title: "proc_pidinfo guards",
                summary: "Lets proc_pidinfo report on processes the caller does not own.",
                target: .firmware(.kernelcache),
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-boot-proc_security_policy",
                title: "Process security policy",
                summary: "Stubs the per-process security policy check to allow.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-boot-spawn_validate_persona",
                title: "Spawn persona validation",
                summary: "Lets a process spawn under a persona it did not inherit.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-boot-thid_should_crash",
                title: "Thread identity crash",
                summary: "Stops a thread-identity mismatch killing the process.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),

            // MARK: Memory

            VPhonePatchDeclaration(
                identifier: "kernel-boot-vm_map_protect",
                title: "vm_map_protect",
                summary: "Allows making an executable mapping writable.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-boot-vm_fault_enter_prepare",
                title: "vm_fault_enter_prepare",
                summary: "Lets a fault install an unsigned executable page.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-boot-shared_region_map",
                title: "Shared region mapping",
                summary: "Lets the patched dyld shared cache be mapped.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: sharedRegionSize,
                title: "Shared region size",
                summary: "Widens the arm64 shared region from 6 GiB to 7 GiB so an iOS 27 cache spans it.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),

            // MARK: Filesystem

            VPhonePatchDeclaration(
                identifier: "kernel-boot-io_secure_bsd_root",
                title: "Secure BSD root",
                summary: "Reports the root device as not security-locked.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-boot-mac_mount",
                title: "MACF mount flags",
                summary: "Lets the guest mount writable over a sealed path.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-cfw-nvram_verify_permission",
                title: "NVRAM permission check",
                summary: "Lets the guest write the NVRAM variables the bootstrap reads.",
                target: .firmware(.kernelcache),
            ),

            // MARK: Sandbox and IOUserClient

            VPhonePatchDeclaration(
                identifier: "kernel-boot-sandbox_ext",
                title: "Extended sandbox hooks",
                summary: "Retargets the remaining vnode and mount sandbox hooks to an allow stub.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-boot-iouc_macf_gate",
                title: "IOUserClient MACF gate",
                summary: "Lets the guest open user clients MACF would refuse.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-boot-iouc_sandbox_gate",
                title: "IOUserClient sandbox gate",
                summary: "Lets a sandboxed process open a user client, as a 27 userland expects.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),

            // MARK: Syscall Surface

            VPhonePatchDeclaration(
                identifier: "kernel-boot-kcall10",
                title: "Kernel call syscall",
                summary: "Installs the syscall the guest tooling uses to call into the kernel.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),

            // MARK: Userland Newer Than the Kernel

            VPhonePatchDeclaration(
                identifier: cssc,
                title: "CSSC instruction compatibility",
                summary: "Emulates scalar CSSC instructions in user-mode exception handling, including before launchd starts, on hosts without native CSSC.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),

            VPhonePatchDeclaration(
                identifier: x1ExceptionPort,
                title: "ARM64E_X1 exception port",
                summary: "Lets launchd's ARM64E_X1 bad-instruction port pass the IPC exception-port policy in spawn port actions, so a spawn does not fail after exec and leave the task without a bank context.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),

            VPhonePatchDeclaration(
                identifier: "kernel-boot-arm64e_x1",
                title: "ARM64E_X1 admission",
                summary: "Admits subtype-12 binaries, enables exec PAC and selects the ARM64E authenticated shared region required by the iOS 27 userland.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),

            VPhonePatchDeclaration(
                identifier: "kernel-boot-di2",
                title: "DiskImages2 client ABI",
                summary: "Matches the DiskImages2 client ABI a 27 userland calls with.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-boot-exec_security_policy_kill",
                title: "Exec security policy kill",
                summary: "Stops the 27 exec security policy killing the process.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-boot-container_manager_upcall_force_success",
                title: "Container manager upcall",
                summary: "Forces the container-manager upcall to succeed.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-boot-iomfb_swapend",
                title: "IOMFB swap-end sizes",
                summary: "Accepts the 27 display driver's swap-end structure sizes.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-boot-fpfs_scoped_open",
                title: "FileProvider scoped open",
                summary: "Scopes the vnode-open check to FileProvider so respring does not loop.",
                target: .firmware(.kernelcache),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: image4Cryptex1VMA2,
                title: "AppleImage4 Cryptex1 MobileAsset FourCCs",
                summary: "Aligns AppleImage4's VMA2 Cryptex1 MobileAsset chip tags (c1av/c1dv) with the unified tags (c1ma/c1md) an iOS 27 userland personalizes against on the 26.4 kernel, so mobileassetd resolves nonce slot handle 0x5.",
                target: .firmware(.kernelcache),
            ),
            VPhonePatchDeclaration(
                identifier: virtioANEChunking,
                title: "VirtIO Neural Engine chunking ABI",
                summary: "Updates the 26.4 donor AppleVirtIONeuralEngineDevice selector-22 chunking dispatch size (0x1c8 -> 0x2c8) and field offsets (csIdentity +0x221, overWriteFileName +0x2a1) after iOS 27 widened genericFileName from 256 to 512 bytes.",
                target: .firmware(.kernelcache),
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-cfw-aks_unlock_bag",
                title: "Keybag unlock arguments",
                summary: "Accepts the five-argument keybag unlock an iOS 26.6-or-newer userland sends, so escrow unlock and encrypted backups work on the 26.4 kernel.",
                target: .firmware(.kernelcache),
            ),

            VPhonePatchDeclaration(
                identifier: FirmwarePatchSetCatalog.paravirtUserClientsPatch,
                title: "Paravirtual device access",
                summary: """
                Lets a process outside an app sandbox open the paravirtual GPU, video decoder, \
                Neural Engine and IOSurface scaler, so daemons and command-line tools get Metal \
                and WebKit decodes video in hardware. Allows only those four device classes by \
                name; every other sandbox denial stays. Without it cameracaptured cannot \
                prewarm its shaders and crash-loops at every boot.
                """,
                target: .firmware(.kernelcache),
            ),

            // MARK: Display

            VPhonePatchDeclaration(
                identifier: FirmwarePatchSetCatalog.proMotionPatch,
                title: "ProMotion",
                summary: """
                Makes the paravirtual display advertise 120 Hz, as a ProMotion panel does, \
                instead of 60 Hz. While it animates the guest renders \
                twice as often, so the host spends up to twice the CPU and GPU on it; turn it \
                off to keep 60 Hz.
                """,
                target: .firmware(.kernelcache),
            ),

            // MARK: Paravirtual GPU

            VPhonePatchDeclaration(
                identifier: FirmwarePatchSetCatalog.paravirtTask3Patch,
                title: "GPU Task3 shader cache",
                summary: """
                The guest GPU driver asks the host for binary version 252 \
                (Task3) while keeping its own features, and writes the owning \
                executable's code-signing hash into each task root. The host \
                retains a separate shader cache for each executable across boots.
                """,
                target: .firmware(.kernelcache),
            ),

            VPhonePatchDeclaration(
                identifier: FirmwarePatchSetCatalog.paravirtGLESPatch,
                title: "OpenGL ES",
                summary: """
                Names AppleMetalGLRenderer as the paravirtual GPU's OpenGL ES renderer, \
                as Apple GPUs do, so apps that create an EAGLContext get OpenGL ES over \
                Metal instead of nil.
                """,
                target: .firmware(.kernelcache),
            ),

            // MARK: VirtIO Memory Balloon

            VPhonePatchDeclaration(
                identifier: FirmwarePatchSetCatalog.virtioBalloonPatch,
                title: "VirtIO memory balloon",
                summary: """
                Fixes AppleVirtIOBalloonMemory's 4 KiB VirtIO PFN to 16 KiB guest-page \
                ratio (4 PFNs per 16 KiB chunk instead of 1) so inflate and deflate match \
                1:1 without kIOReturnUnderflow, and skips zero-filling balloon pages so \
                boot-time RAM ceiling reservations stay unfaulted on the host.
                """,
                target: .firmware(.kernelcache),
            ),
        ],
        requires: ["vphone.kernel.base"],
        provides: ["vphone.kernel.cfw"],
        after: ["vphone.kernel.base"],
    )
}
