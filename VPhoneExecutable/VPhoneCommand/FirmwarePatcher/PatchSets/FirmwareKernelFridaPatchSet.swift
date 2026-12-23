// FirmwareKernelFridaPatchSet.swift — Manifest for the Frida Stalker relaxations.
//
// Two kernel checks stand between Frida's Stalker and a working trace: the
// entitlement flag thread_set_state wants, and the immutability vm_map_delete
// enforces over code pages. Two more stand between Frida and some targets: the
// TPRO state dyld asserts on entry, which aborts spawned apps, and the per-process
// syscall filters, which deny the agent inside filtered daemons. Those two are
// ported from mowisec/frida_patches_srd. A fifth lets an instrumented process
// fork: the child of a parent holding Apple's `com.apple.private.cs.debugger`
// keeps the code-signing monitor's debug-region association of the pages Frida
// rewrote, which fork does not carry over. None is needed to boot, and all but the last widen what any
// process in the guest can do, so this set is opt-in — no preset that a VM gets
// by default includes it.
//
// Three more are experimental relaxations of the same thread_set_state
// permission chain, for the refusals the entitlement flag alone does not cover:
// the three clauses that can refuse on their own. Clearing TSSF_CHECK_ENTITLEMENT is not enough on its own
// because the fast-allow also requires TH_IN_MACH_EXCEPTION clear on the target
// thread, so a thread stopped in a Mach exception still walks the whole chain.
// A stock frida-server then passes it on its own entitlement; a caller without
// `com.apple.private.thread-set-state` is refused.
//
// One checkbox per clause rather than one switch, so a guest can be set up for
// the tool in hand without anyone editing a kernelcache. Each ships off
// everywhere, `experimental` included, so carrying one costs nothing until
// someone chooses it.
//
// Gated to cloudOS 26.4 and newer, where these shapes were verified. The
// thread_set_state flag and the syscall filters also have their shape on the
// iOS 18 research board kernels (cloudOS 18.x); TPRO and the immutable-code
// check do not exist there in this form.

import Foundation
import VPhonePatchKit

public enum FirmwareKernelFridaPatchSet {
    public static let identifier = "com.vphone.patchset.kernel.frida"

    private static let fridaCapable = VPhonePatchApplicability(cloudOS: .atLeast(major: 26, minor: 4))
    // The audit-token clause only reports on 26.4 and 26.5; 26.6 is the first
    // release where it returns KERN_NO_ACCESS, so before that there is nothing
    // for the patch to stop.
    private static let fridaAuditEnforcing = VPhonePatchApplicability(cloudOS: .atLeast(major: 26, minor: 6))
    private static let fridaCapableWithIOS18 = VPhonePatchApplicability(
        cloudOS: .oneOf([.atLeast(major: 26, minor: 4), .major(18)]),
    )

    public static let manifest = VPhonePatchSetManifest(
        identifier: identifier,
        name: "Frida Stalker",
        summary: "Kernel relaxations Frida's Stalker needs to trace and rewrite code pages",
        patches: [
            VPhonePatchDeclaration(
                identifier: "kernel-exp-frida_thread_set_state_entitlement_flag",
                title: "thread_set_state entitlement",
                summary: "Drops the entitlement flag thread_set_state checks, so Stalker can set thread state.",
                target: .firmware(.kernelcache),
                applicability: fridaCapableWithIOS18,
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-exp-frida_tss_clause_exception",
                title: "In-exception cross-task writes",
                summary: "Experimental: drops the clause refusing thread_set_state from another task while the target thread is inside a Mach exception, unless the caller is entitled. A stock frida-server does not need this — it carries com.apple.private.thread-set-state, so the clause lets it through — but a debugger or injector without that entitlement is refused here on every spawn it breakpoints, and the entitlement patch alone does not cover it.",
                target: .firmware(.kernelcache),
                applicability: fridaCapable,
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-exp-frida_tss_clause_audit",
                title: "Audit-token pid clause off",
                summary: "Experimental: drops the clause refusing thread_set_state when the caller's audit token names a different process than the target, together with the violation report it files. Frida does not reach this clause — it installs EXCEPTION_DEFAULT handlers, so the kernel never applies state from its reply — but a tool whose handler uses an EXCEPTION_STATE behavior does. Carried so every clause that can refuse is selectable.",
                target: .firmware(.kernelcache),
                applicability: fridaAuditEnforcing,
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-exp-frida_tss_clause_debug_flavors",
                title: "Debug-register flavors",
                summary: "Experimental, for Frida: lets the ARM_DEBUG_STATE thread-state flavors through without an entitlement, so Frida and lldb can set hardware breakpoints and watchpoints in the guest. This has an effect only when the thread_set_state entitlement patch is off — with that flag cleared the kernel allows the call before this clause is reached — which makes it the narrow alternative to it. Other flavors keep their checks.",
                target: .firmware(.kernelcache),
                applicability: fridaCapable,
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-exp-frida_vm_map_delete_immutable_code",
                title: "Immutable code deletion",
                summary: "Lets vm_map_delete remove an immutable code mapping, which Stalker rewrites over.",
                target: .firmware(.kernelcache),
                applicability: fridaCapable,
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-exp-frida_tpro_off",
                title: "TPRO off",
                summary: "Turns TPRO off system-wide, so dyld's TPRO entry check cannot abort an app Frida spawns.",
                target: .firmware(.kernelcache),
                applicability: fridaCapable,
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-exp-frida_syscall_filter_off",
                title: "Syscall filters off",
                summary: "Ignores per-process syscall filters, so Frida's agent survives inside filtered daemons such as trustd or backboardd.",
                target: .firmware(.kernelcache),
                // 26.1 for the iOS 16/17 experimental pairings, 26.4+ and iOS 18
                // for the Frida-capable standard presets; union of #802 and #808.
                applicability: VPhonePatchApplicability(cloudOS: .oneOf([
                    .release(major: 26, minor: 1), .atLeast(major: 26, minor: 4), .major(18),
                ])),
            ),
            VPhonePatchDeclaration(
                identifier: "kernel-exp-frida_fork_inherit_invalid_code",
                title: "Fork inherits invalid code",
                summary: "Lets a fork child keep executing the code pages its parent rewrote, as the parent could, when the parent holds com.apple.private.cs.debugger. Other processes, exec and spawn are unchanged.",
                target: .firmware(.kernelcache),
                applicability: fridaCapable,
            ),
        ],
        requires: ["vphone.kernel.cfw"],
        provides: ["vphone.kernel.frida"],
        after: ["vphone.kernel.cfw"],
    )
}
