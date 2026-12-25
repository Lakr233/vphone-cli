// KernelTableRowTests.swift — Rows of the kernel's tables are checked before they are written.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

struct KernelTableRowTests {
    // MARK: - The signed type

    /// The values of the cloudOS 26.1 to 27.2 kernels for functions whose type XNU
    /// publishes, and the one clang documents for `void (*)(void *)`.
    @Test(arguments: [
        ("FiPPPE", 0xBCAD), // sy_call_t
        ("FiPE", 0x307A), // mpo_system_check_nfsd_t
        ("FiPiE", 0x50C7), // mpo_system_check_reboot_t
        ("FiPPPPPPPPPiE", 0x3FDF), // mpo_vnode_check_exec_t
        ("FiPPPiiiPE", 0x438D), // mpo_file_check_mmap_t
        ("FiPPPPPPPPPPPE", 0x1042), // mpo_vnode_check_rename_t
        ("FiPPP8timespec8timespecE", 0x7966), // mpo_vnode_check_setutimes_t
    ] as [(String, UInt16)])
    func `the discriminator is clang's`(encoding: String, discriminator: UInt16) {
        #expect(KernelFunctionPointerType(encoding: encoding).discriminator == discriminator)
    }

    // MARK: - mac_policy_ops

    /// The hooks both layers use, by row.
    private static let hooks: [Int: UInt16] = [
        36: 0x438D, 87: 0xBD41, 88: 0x1586, 91: 0xBCAD, 120: 0x1042,
        201: 0x6827, 202: 0xBCAD, 203: 0x6827, 204: 0xBCAD, 205: 0x50C7, 206: 0x307A, 207: 0x307A, 208: 0x50C7,
        209: 0x307A, 210: 0xBCAD, 245: 0xBD41, 249: 0x6827, 250: 0x6827, 252: 0x1586, 254: 0x61DE, 255: 0xBD41,
        256: 0x61DE, 257: 0xBD41, 258: 0x3FDF, 259: 0x421A, 260: 0xBD41, 261: 0x1586, 264: 0x1FB5, 265: 0xBCAD,
        267: 0x1586, 270: 0xBCAD, 275: 0x61DE, 276: 0xBD41, 277: 0x1586, 278: 0x1586, 279: 0x4B16, 280: 0x7966,
        281: 0x61DE, 282: 0x61DE, 283: 0x1FB5, 316: 0xBCAD,
    ]

    /// A kernel with a Sandbox policy whose rows start `shift` rows late.
    private func policyKernel(shift: Int = 0, empty: Set<Int> = []) throws -> (kernel: KernelImageFixture, table: Int) {
        var kernel = KernelImageFixture()
        _ = kernel.string("policy")
        let name = kernel.string("Sandbox")
        let fullName = kernel.string("Seatbelt sandbox policy")
        let hook = try kernel.function([
            0xD503_237F, // pacibsp
            0x5280_0020, // mov w0, #1
            0xD65F_0FFF, // retab
        ])
        try kernel.function([
            0xD280_0000, // mov x0, #0
            0xD65F_03C0, // ret
        ])
        var rows = [UInt64](repeating: 0, count: 320)
        for (row, type) in Self.hooks where !empty.contains(row) {
            rows[row + shift] = KernelImageFixture.signed(hook, type)
        }
        let table = kernel.data(rows)
        _ = kernel.data([UInt64(name), UInt64(fullName), 0, 0, UInt64(table)])
        return (kernel, table)
    }

    @Test func `a table with the known hooks is patched`() throws {
        let (kernel, table) = try policyKernel()
        let extended = kernel.customFirmwarePatcher
        #expect(extended.patchSandboxHooksExtended())
        let rows = extended.patches.map { ($0.fileOffset - table) / 8 }
        #expect(Set(rows) == Set(Self.hooks.keys.filter { $0 > 200 }))
        let base = kernel.basePatcher
        #expect(base.patchSandbox())
        #expect(base.patches.count == 10)
    }

    /// cloudOS 27 has no `vnode_check_readlink` hook: nothing to allow there.
    @Test func `an empty row is no other layout`() throws {
        let extended = try policyKernel(empty: [270]).kernel.customFirmwarePatcher
        #expect(extended.patchSandboxHooksExtended())
        #expect(!extended.patches.contains { $0.patchID.hasSuffix(".270") })
    }

    @Test func `a table with another layout is refused`() throws {
        let kernel = try policyKernel(shift: 1).kernel
        let extended = kernel.customFirmwarePatcher
        #expect(!extended.patchSandboxHooksExtended())
        #expect(extended.patches.isEmpty)
        let base = kernel.basePatcher
        #expect(!base.patchSandbox())
        #expect(base.patches.isEmpty)
    }

    // MARK: - sysent

    /// A system call table whose row 439 is `kas_info` when `shift` is 0.
    private func systemCallKernel(shift: Int = 0) throws -> (kernel: KernelImageFixture, row: Int) {
        var kernel = KernelImageFixture()
        let call = try kernel.function([
            0xD503_237F, // pacibsp
            0xD65F_0FFF, // retab
        ])
        let munge = try kernel.function([
            0xD503_237F, // pacibsp
            0xD65F_0FFF, // retab
        ])
        func row(_ returnType: UInt64, _ arguments: UInt64, _ bytes: UInt64) -> [UInt64] {
            [KernelImageFixture.signed(call, 0xBCAD), KernelImageFixture.signed(munge, 0x1234), returnType | arguments << 32 | bytes << 48]
        }
        var rows = [[UInt64]](repeating: row(1, 0, 0), count: 558)
        rows[1] = row(0, 1, 4)
        rows[3] = row(6, 3, 12)
        rows[4] = row(6, 3, 12)
        rows[200] = row(1, 8, 32)
        rows[439 + shift] = row(1, 3, 12)
        rows[440 + shift] = row(1, 5, 20)
        let table = kernel.data(rows.flatMap(\.self))
        return (kernel, table + 439 * 24)
    }

    @Test func `kas_info becomes kcall10`() throws {
        let (kernel, row) = try systemCallKernel()
        let patcher = kernel.customFirmwarePatcher
        #expect(patcher.patchKcall10())
        #expect(patcher.patches.map(\.patchID) == [
            "kernel-boot-kcall10.cave", "kernel-boot-kcall10.sy_call", "kernel-boot-kcall10.sy_munge", "kernel-boot-kcall10.sysent_meta",
        ])
        #expect(patcher.patches.dropFirst().map(\.fileOffset) == [row, row + 8, row + 16])
    }

    @Test func `another system call at that number is refused`() throws {
        let patcher = try systemCallKernel(shift: 1).kernel.customFirmwarePatcher
        #expect(!patcher.patchKcall10())
        #expect(patcher.patches.isEmpty)
    }
}
