@testable import FirmwarePatcher
import Foundation
import Img4tool
import Testing
import VPhoneCoreKit
import VPhonePatchKit

/// Preboot component payload replacement (TXM, SPTM, DeviceTree, kernelcache)
/// and `FirmwarePipeline.patchPrebootComponentFile` / unpatched-original
/// retention used by `cfw update-preboot` and offline template upgrades.
@Suite("Preboot component update")
struct CustomFirmwarePrebootUpdateTests {
    private func im4p(_ fourcc: String, _ payload: [UInt8]) throws -> Data {
        try IM4P(fourcc: fourcc, description: "test", payload: Data(payload)).data
    }

    private func img4(im4p: Data, manifest: Data, restoreInfo: Data? = nil) -> Data {
        var elements = [DERTestEncoder.ia5String("IMG4"), im4p, DERTestEncoder.element(tag: 0xA0, value: manifest)]
        if let restoreInfo {
            elements.append(DERTestEncoder.element(tag: 0xA1, value: restoreInfo))
        }
        return DERTestEncoder.sequence(elements)
    }

    @Test
    func `TXM, SPTM and DeviceTree payload swaps preserve signed IM4M manifests and reject wrong fourccs`() throws {
        let manifest = Data((0 ..< 64).map { UInt8(truncatingIfNeeded: $0 * 5 + 1) })
        let restoreInfo = Data((0 ..< 24).map { UInt8(truncatingIfNeeded: $0 * 3 + 7) })

        for (fourcc, wrongFourcc) in [("trxm", "krnl"), ("sptm", "trxm"), ("dtre", "sptm")] {
            let old = try im4p(fourcc, [0x01, 0x02, 0x03, 0x04])
            let new = try im4p(fourcc, [0x05, 0x06, 0x07, 0x08])
            let preboot = img4(im4p: old, manifest: manifest, restoreInfo: restoreInfo)

            let updated = try #require(try CustomFirmwarePostRestoreDeviceTree.firmwareReplacingPayload(
                prebootIMG4: preboot,
                patchedComponent: new,
                expectedFourcc: fourcc,
            ))
            let children = try DERTestEncoder.children(of: updated)
            #expect(children.count == 4)
            #expect(children[1] == new)
            #expect(children[2] == DERTestEncoder.element(tag: 0xA0, value: manifest))
            #expect(children[3] == DERTestEncoder.element(tag: 0xA1, value: restoreInfo))

            // Identical payload is a no-op so unchanged components do not touch Disk.img.
            #expect(try CustomFirmwarePostRestoreDeviceTree.firmwareReplacingPayload(
                prebootIMG4: updated,
                patchedComponent: new,
                expectedFourcc: fourcc,
            ) == nil)

            // Mismatched fourcc is refused.
            #expect(throws: PatcherError.self) {
                _ = try CustomFirmwarePostRestoreDeviceTree.firmwareReplacingPayload(
                    prebootIMG4: preboot,
                    patchedComponent: try im4p(wrongFourcc, [0x09]),
                    expectedFourcc: fourcc,
                )
            }
        }
    }

    @Test
    func `patchPrebootComponentFile skips SPTM on cloudOS 26+ without modifying the pristine file`() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("preboot-sptm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let sptmFile = tmp.appendingPathComponent("sptm.im4p")
        let original = try im4p("sptm", [0x10, 0x20, 0x30, 0x40])
        try original.write(to: sptmFile)

        let pipeline = FirmwarePipeline(
            vmDirectory: tmp,
            variant: .jb,
            verbose: false,
            preset: FirmwarePatchSetCatalog.standardPreset,
        )
        let changed = try pipeline.patchPrebootComponentFile(
            .sptm,
            at: sptmFile,
            iOSBase: VPhoneVersion("26.5"),
            cloudOS: VPhoneVersion("26.5"),
        )
        #expect(!changed)
        #expect(try Data(contentsOf: sptmFile) == original)
    }

    @Test
    func `patchPrebootComponentFile refuses non-Preboot components`() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("preboot-refuse-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let file = tmp.appendingPathComponent("ibss.im4p")
        try im4p("ibss", [1, 2, 3]).write(to: file)

        let pipeline = FirmwarePipeline(
            vmDirectory: tmp,
            variant: .jb,
            verbose: false,
            preset: FirmwarePatchSetCatalog.standardPreset,
        )
        #expect(throws: PatcherError.self) {
            _ = try pipeline.patchPrebootComponentFile(
                .iBSS,
                at: file,
                iOSBase: VPhoneVersion("26.5"),
                cloudOS: VPhoneVersion("26.5"),
            )
        }
    }
}
