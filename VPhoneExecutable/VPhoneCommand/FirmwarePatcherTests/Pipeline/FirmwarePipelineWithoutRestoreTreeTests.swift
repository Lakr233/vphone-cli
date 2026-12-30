// FirmwarePipelineWithoutRestoreTreeTests.swift — What is left once the restore tree is gone.
//
// A template never keeps its restore tree, and `vm create` and `cfw install`
// remove it from any other VM. `cfw update-kernel` and `fw kernelcache` still
// have to find the research board kernelcache a mix is built from, which
// `fw patch` put aside in `FirmwareOriginals`.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhoneCoreKit
import VPhonePatchKit

struct FirmwarePipelineWithoutRestoreTreeTests {
    private static let shipped = Data("the research board's kernelcache".utf8)

    /// A VM folder as a template leaves it, holding `files` in its originals.
    private func withVM(_ files: [String], _ test: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let originals = root.appendingPathComponent("FirmwareOriginals/iPhone19,4_27.2_24B91020_Restore")
        try FileManager.default.createDirectory(at: originals, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for file in files {
            try Self.shipped.write(to: originals.appendingPathComponent(file))
        }
        try test(root)
    }

    @Test(arguments: [VPhoneGuestDevice.iPhone17_3, .watch7_18])
    func `the mix is built from the kept original`(device: VPhoneGuestDevice) throws {
        try withVM(["kernelcache.release.vresearch101", "kernelcache.research.vresearch101"]) { root in
            try VPhoneVirtualMachineManifest.newVM().updating(guestDevice: device)
                .write(to: root.appendingPathComponent("config.plist"))
            let input = try #require(try FirmwarePipeline(vmDirectory: root, variant: .jb).researchBoardKernelcache())
            #expect(input.kernelcache == Self.shipped)
            #expect(input.guest == device.family.rawValue)
            #expect(input.restoreTree.lastPathComponent == "iPhone19,4_27.2_24B91020_Restore")
        }
    }

    @Test func `a kext is linked into the vphone600 kernelcache as shipped, not as patched`() throws {
        let name = "kernelcache.research.vphone600"
        try withVM([name]) { root in
            let pipeline = FirmwarePipeline(vmDirectory: root, variant: .jb)
            func kernelcache() throws -> Data? {
                guard let url = try pipeline.nativeKernelcache() else { return nil }
                return try Data(contentsOf: url)
            }
            // With the restore tree gone, and with it there but already patched.
            #expect(try kernelcache() == Self.shipped)
            let tree = root.appendingPathComponent("iPhone19,4_27.2_24B91020_Restore")
            try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
            try Data("patched".utf8).write(to: tree.appendingPathComponent(name))
            func write(deviceTree: String) throws {
                let components = ["KernelCache": name, "RestoreDeviceTree": deviceTree].mapValues { ["Info": ["Path": $0]] }
                try PropertyListSerialization.data(fromPropertyList: ["BuildIdentities": [["Manifest": components]]], format: .xml, options: 0)
                    .write(to: tree.appendingPathComponent("BuildManifest.plist"))
            }
            try write(deviceTree: "Firmware/all_flash/DeviceTree.vphone600ap.im4p")
            #expect(try kernelcache() == Self.shipped)
            // A cloudOS with the research board alone boots a mix instead.
            try write(deviceTree: "Firmware/all_flash/DeviceTree.vresearch101ap.im4p")
            #expect(try pipeline.nativeKernelcache() == nil)
        }
        try withVM(["kernelcache.release.vresearch101"]) { root in
            let kernelcache = try FirmwarePipeline(vmDirectory: root, variant: .jb).nativeKernelcache()
            #expect(kernelcache == nil)
        }
    }

    @Test func `a VM that kept no research board kernelcache still asks for the restore tree`() throws {
        try withVM(["kernelcache.research.vphone600"]) { root in
            #expect(throws: PatcherError.self) {
                try FirmwarePipeline(vmDirectory: root, variant: .jb).researchBoardKernelcache()
            }
        }
    }
}
