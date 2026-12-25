@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

@Suite("What a kernel offers its userland")
struct KernelUserlandInterfaceTests {
    private static func read(_ interface: KernelUserlandInterface, _ change: (inout SyntheticKernel) throws -> Void = { _ in }) throws
        -> KernelUserlandInterface
    {
        var kernel = try SyntheticKernel(offering: interface)
        try change(&kernel)
        return try .read(from: kernel.image().data)
    }

    @Test(arguments: [
        KernelUserlandInterface.iOS27, .beforeIOS27,
        // cloudOS 26.1, and a HomeView.
        .init(frameSize: 0x560, sharedRegionSize: 0x1_8000_0000, diskImagesInterface: 9, asksContainerManager: true),
        .init(frameSize: 0x830, sharedRegionSize: 0xE_4000_0000, diskImagesInterface: 11, mobileAssetTag: "c1ma"),
        .init(frameSize: 0x588, sharedRegionSize: 0x1_8000_0000, diskImagesInterface: 9, mobileAssetTag: "c1av", asksContainerManager: true),
    ])
    func `reads each value where the kernel uses it`(interface: KernelUserlandInterface) throws {
        #expect(try Self.read(interface) == interface)
    }

    @Test func `the region's base may be added negated`() throws {
        var interface = KernelUserlandInterface.iOS27
        interface.sharedRegionSize = nil
        let read = try Self.read(interface) {
            try $0.function("in shared region", SyntheticKernel.regionCheck(size: 0xE_4000_0000, addingNegatedBase: true))
        }
        #expect(read == .iOS27)
    }

    @Test func `the header tells plain arm64`() throws {
        var image = try SyntheticKernel(offering: .beforeIOS27).image().data
        for (subtype, plain): (UInt8, Bool) in [(0, true), (1, true), (2, false), (12, false)] {
            image[8] = subtype
            #expect(try KernelUserlandInterface.read(from: image).isPlainARM64 == plain)
        }
    }

    // MARK: - Refusals

    @Test func `a frame size two table rows share is not the display's`() throws {
        let read = try Self.read(.iOS27) {
            $0.data.append(.init(name: "other methods", content: SyntheticKernel.methodRow("swap", size: 0x6E0)))
        }
        #expect(read.frameSize == nil)
    }

    @Test func `a frame size needs the table and the handler`() throws {
        #expect(try Self.read(.iOS27) { kernel in kernel.data.removeAll { $0.name == "methods" } }.frameSize == nil)
        #expect(try Self.read(.iOS27) { kernel in
            let compare = try SyntheticKernel.word(ARM64Encoder.encodeCmpWImmediate(rn: 2, imm12: 0x6E0))
            let other = try SyntheticKernel.word(ARM64Encoder.encodeCmpWImmediate(rn: 3, imm12: 0x6E0))
            try kernel.replace(in: "swap", compare, with: [.word(other)])
        }.frameSize == nil)
    }

    @Test func `two disk image versions are none`() throws {
        let read = try Self.read(.iOS27) { try $0.function("another client", SyntheticKernel.interfaceCheck(version: 12)) }
        #expect(read.diskImagesInterface == nil)
        // The same version in every function that logs the message is one.
        #expect(try Self.read(.iOS27) { try $0.function("another client", SyntheticKernel.interfaceCheck(version: 11)) } == .iOS27)
    }

    @Test func `two regions are none, and a smaller range is no region`() throws {
        #expect(try Self.read(.iOS27) {
            try $0.function("another region", SyntheticKernel.regionCheck(size: 0x1_8000_0000))
        }.sharedRegionSize == nil)
        #expect(try Self.read(.iOS27) {
            try $0.function("another range", SyntheticKernel.regionCheck(size: 0x1000_0000))
        } == .iOS27)
    }

    @Test func `a kernel without the chips has no tag`() throws {
        #expect(try Self.read(.iOS27) { kernel in kernel.data.removeAll { $0.name == "vma2" } }.mobileAssetTag == nil)
    }

    @Test func `what is not a kernel is refused`() {
        #expect(throws: (any Error).self) { try KernelUserlandInterface.read(from: Data(count: 0x1000)) }
    }
}

@Suite("Kernel patches a guest needs")
struct KernelGuestNeedsTests {
    private static let cloudOS261 = KernelUserlandInterface(
        frameSize: 0x560, sharedRegionSize: 0x1_8000_0000, diskImagesInterface: 9, asksContainerManager: true,
    )
    private static let cloudOS264 = KernelUserlandInterface(
        frameSize: 0x588, sharedRegionSize: 0x1_8000_0000, diskImagesInterface: 9, mobileAssetTag: "c1av", asksContainerManager: true,
    )
    private static let homeView = KernelUserlandInterface(
        frameSize: 0x830, sharedRegionSize: 0xE_4000_0000, diskImagesInterface: 11, mobileAssetTag: "c1ma",
    )

    private static func isNotNeeded(_ need: KernelGuestNeed) -> Bool {
        if case .notNeeded = need { true } else { false }
    }

    @Test(arguments: [KernelUserlandInterface.iOS27, homeView])
    func `an iOS 27 userland on a 26 point 4 kernel needs all of them`(guest: KernelUserlandInterface) {
        let needs = KernelGuestNeeds(kernel: Self.cloudOS264, guest: guest)
        for need in [
            needs.frameSize, needs.sharedRegionSize, needs.diskImages, needs.mobileAssetTag, needs.containerManager, needs.fileProvider,
        ] {
            #expect(need == .needed)
        }
        #expect(needs.kernelIsOlder)
        #expect(needs.clientsSendWiderFrame == true)
    }

    @Test(arguments: [KernelUserlandInterface.iOS27, homeView, .beforeIOS27, cloudOS261])
    func `a cloudOS 27 kernel needs none of them for any userland`(guest: KernelUserlandInterface) {
        let needs = KernelGuestNeeds(kernel: .iOS27, guest: guest)
        #expect(needs.sharedRegionSize == .inPlace)
        #expect(needs.mobileAssetTag == .inPlace)
        for need in [needs.frameSize, needs.diskImages, needs.containerManager, needs.fileProvider] {
            #expect(Self.isNotNeeded(need))
        }
        #expect(!needs.kernelIsOlder)
    }

    /// The display of a guest that sends the size the kernel takes would stay black
    /// with the patch: the kernel compares the size exactly.
    @Test(arguments: [cloudOS261, cloudOS264], [KernelUserlandInterface.beforeIOS27, cloudOS261])
    func `an earlier userland on an earlier kernel needs none of them`(
        kernel: KernelUserlandInterface, guest: KernelUserlandInterface,
    ) {
        let needs = KernelGuestNeeds(kernel: kernel, guest: guest)
        for need in [
            needs.frameSize, needs.sharedRegionSize, needs.diskImages, needs.mobileAssetTag, needs.containerManager, needs.fileProvider,
        ] {
            #expect(Self.isNotNeeded(need))
        }
        #expect(!needs.kernelIsOlder)
        #expect(needs.clientsSendWiderFrame == false)
    }

    @Test func `a kernel without the chip needs no tag`() {
        #expect(Self.isNotNeeded(KernelGuestNeeds(kernel: Self.cloudOS261, guest: .iOS27).mobileAssetTag))
    }

    @Test func `a value nobody could read decides nothing`() {
        let blank = KernelUserlandInterface()
        for needs in [KernelGuestNeeds(kernel: Self.cloudOS264, guest: blank), KernelGuestNeeds(kernel: blank, guest: .iOS27)] {
            for need in [needs.frameSize, needs.sharedRegionSize, needs.diskImages, needs.fileProvider] {
                guard case .unread = need else {
                    Issue.record("\(need) from a value that was not read")
                    continue
                }
            }
        }
        #expect(KernelGuestNeeds(kernel: Self.cloudOS264, guest: blank).clientsSendWiderFrame == nil)
    }

    // MARK: - In the patcher

    /// A patcher over a synthetic kernel, stopped before the patches for the guest.
    private static func patcher(
        kernel: KernelUserlandInterface, guest: KernelUserlandInterface?,
    ) throws -> KernelCustomFirmwarePatcher {
        let patcher = try KernelCustomFirmwarePatcher(data: SyntheticKernel(offering: kernel).image().data, verbose: false)
        let identifiers = KernelCustomFirmwarePatcher.patchesForGuest
        patcher.gate = VPhonePatchGate(
            declared: identifiers.union([FirmwareKernelCustomFirmwarePatchSet.x1ExceptionPort, "kernel-boot-arm64e_x1"]),
            enabled: identifiers,
        )
        patcher.parseMachO()
        patcher.buildADRPIndex()
        patcher.guest = guest
        patcher.compareWithGuest()
        patcher.patchIoucSandboxForGuest()
        try patcher.patchForGuestBeforeGroupB()
        patcher.patchForGuestAfterGroupC()
        return patcher
    }

    private static let decidedByComparison = KernelCustomFirmwarePatcher.patchesForGuest
        .subtracting([FirmwareKernelCustomFirmwarePatchSet.tvTPROPagers])

    @Test func `a pairing that needs nothing is no miss`() throws {
        let native = try Self.patcher(kernel: .iOS27, guest: .iOS27)
        #expect(native.patches.isEmpty)
        #expect(native.patchesInPlace == [
            FirmwareKernelCustomFirmwarePatchSet.sharedRegionSize, FirmwareKernelCustomFirmwarePatchSet.image4Cryptex1VMA2,
        ])
        // The user client gate is looked for on every pairing, and this kernel has none.
        let looked: Set = ["kernel-boot-iouc_sandbox_gate"]
        #expect(Set(native.patchesNotNeeded.keys).union(native.patchesInPlace) == Self.decidedByComparison.subtracting(looked))

        let older = try Self.patcher(kernel: Self.cloudOS264, guest: .beforeIOS27)
        #expect(older.patches.isEmpty)
        #expect(older.patchesInPlace.isEmpty)
        #expect(Set(older.patchesNotNeeded.keys) == Self.decidedByComparison.subtracting([FirmwarePatchSetCatalog.paravirtUserClientsPatch]))
    }

    @Test func `the tags are written for a userland that asks for them`() throws {
        let patcher = try Self.patcher(kernel: Self.cloudOS264, guest: .iOS27)
        let identifier = FirmwareKernelCustomFirmwarePatchSet.image4Cryptex1VMA2
        #expect(Set(patcher.patches.map(\.patchID)).isSuperset(of: ["\(identifier).vma2", "\(identifier).dfu_vma2"]))
        // The sites this synthetic kernel lacks stay unexplained, so they are misses.
        #expect(patcher.patchesNotNeeded["kernel-boot-fpfs_scoped_open"] == nil)
        #expect(!patcher.patchesInPlace.contains("kernel-boot-fpfs_scoped_open"))
    }

    @Test func `a value nobody could read leaves its patch unexplained`() throws {
        var guest = KernelUserlandInterface.iOS27
        guest.frameSize = nil
        let patcher = try Self.patcher(kernel: Self.cloudOS264, guest: guest)
        for identifier in ["kernel-boot-iomfb_swapend", "kernel-boot-iouc_sandbox_gate", FirmwarePatchSetCatalog.paravirtUserClientsPatch] {
            #expect(patcher.patchesNotNeeded[identifier] == nil)
            #expect(!patcher.patchesInPlace.contains(identifier))
        }
    }

    @Test func `without the guest's kernel nothing is decided`() throws {
        let patcher = try Self.patcher(kernel: Self.cloudOS264, guest: nil)
        #expect(patcher.patches.isEmpty)
        #expect(patcher.patchesInPlace.isEmpty)
        #expect(patcher.patchesNotNeeded.isEmpty)
    }
}
