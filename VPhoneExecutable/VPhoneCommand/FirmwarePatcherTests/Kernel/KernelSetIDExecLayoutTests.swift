// KernelSetIDExecLayoutTests.swift — What is read from the kernel's set-uid path, and what is named when it is not there.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

@Suite("Set-uid exec layout")
struct KernelSetIDExecLayoutTests {
    @Test(arguments: [false, true]) func `every value comes from the kernel`(is27: Bool) throws {
        let flags: UInt32 = is27 ? 0x444 : 0x454
        let (image, places) = try SyntheticKernel.setID(.init(setFlags: flags, clearedFlags: flags, is27: is27)).image()
        let pad = is27 ? 4 : 0
        let layout = try KernelHookCredLabelTests.patcher(image).readSetIDExecLayout()
        #expect(try layout == KernelSetIDExecLayout(
            vfsContextCurrent: #require(places["vfs_context_current"]),
            vnodeGetattr: #require(places["vnode_getattr"]) + pad,
            threadReadOnly: 0x3F0,
            threadProcess: 0x18,
            processFlags: Int(flags),
            credentialUID: 0x18,
            credentialGID: 0x28,
            attributeUID: 0x44,
            attributeGID: 0x48,
            attributeMode: 0x4C,
            attributeSize: 0x1C8,
            attributeRequest: 0x200_0012_0390,
            policyOperations: 0x20,
            hookSlot: 18,
            hookDiscriminator: 0xEC79,
        ))
    }

    @Test(arguments: KernelHookCredLabelTests.gaps) func `the log names what is missing when`(gap: KernelHookCredLabelTests.Gap) throws {
        var kernel = SyntheticKernel.setID(.init(is27: gap.is27))
        try gap.change(&kernel)
        let patcher = try KernelHookCredLabelTests.patcher(kernel.image().data)
        guard let missing = gap.missing else {
            #expect(throws: Never.self) { try patcher.readSetIDExecLayout() }
            return
        }
        let error = #expect(throws: KernelLayoutError.self) { try patcher.readSetIDExecLayout() }
        #expect(error?.missing.contains(missing) == true, "\(error?.missing ?? "")")
    }
}
