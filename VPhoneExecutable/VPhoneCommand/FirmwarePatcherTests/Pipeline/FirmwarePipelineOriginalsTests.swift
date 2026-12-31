// FirmwarePipelineOriginalsTests.swift — `fw patch` is re-runnable.
//
// The defect these cover: the pipeline patched each boot-chain file in place, so a
// second run fed the patchers the first run's output, they found none of the
// shapes they had already replaced, and the component failed with
// `Patch site not found: iBSS`. `fw prepare` refuses to re-extract over an
// existing restore tree, so a VM could be patched exactly once. See
// FirmwarePipelineOriginals.swift.
//
// The real boot chain needs firmware fixtures that are not in this repository, so
// these drive `patchComponents` over a synthetic component with a patcher whose
// behaviour is known: it rewrites one byte, and — like every real patcher — finds
// nothing once that byte is already rewritten. `noOriginals` reproduces the old
// behaviour from the same harness, so the test that proves the fix and the test
// that proves the defect differ only in the descriptor.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhoneCoreKit
import VPhonePatchKit

// MARK: - Harness

/// A patcher that flips `data[0]` from `0x00` to `0xAA`, and reports no site once
/// it has been flipped — the shape every real patcher has, and the reason patching
/// an already patched file fails instead of being a no-op.
private final class OnceOnlyBytePatcher: Patcher {
    let component = "iBSS"
    let verbose = false
    let data: Data

    init(data: Data) {
        self.data = data
    }

    func findAll() throws -> [PatchRecord] {
        guard data.first == 0x00 else { return [] }
        return [
            PatchRecord(
                patchID: "test-once",
                component: component,
                fileOffset: 0,
                originalBytes: Data([0x00]),
                patchedBytes: Data([0xAA]),
                description: "flip the first byte",
            ),
        ]
    }

    func apply() throws -> Int {
        1
    }
}

/// Bytes in, bytes out. The shipped loader repackages IM4P containers, which these
/// synthetic files are not.
private struct RawFirmwareLoader: FirmwarePipeline.FirmwareLoader, Sendable {
    func load(from url: URL) throws -> Data {
        try Data(contentsOf: url)
    }

    func save(_ data: Data, to url: URL) throws {
        try data.write(to: url)
    }
}

/// A VM directory holding one restore tree with one patchable file in it.
private struct FakeVM {
    let root: URL
    let restoreDir: URL
    let componentURL: URL

    init() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        restoreDir = root.appendingPathComponent("iPhone17,3_26.6.2_23G90_Restore")
        componentURL = restoreDir.appendingPathComponent("Firmware/dfu/iBSS.im4p")
        try FileManager.default.createDirectory(
            at: componentURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
        )
        try Data([0x00, 0x11, 0x22]).write(to: componentURL)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    var componentBytes: Data {
        (try? Data(contentsOf: componentURL)) ?? Data()
    }

    var stashURL: URL {
        root.appendingPathComponent(FirmwarePipeline.originalsDirectoryName)
            .appendingPathComponent("iPhone17,3_26.6.2_23G90_Restore/Firmware/dfu/iBSS.im4p")
    }

    func pipeline() -> FirmwarePipeline {
        FirmwarePipeline(vmDirectory: root, variant: .jb, verbose: false, loader: RawFirmwareLoader())
    }

    /// The descriptor under test. `patched` false leaves the component with no
    /// factories, which is what a preset that drops the whole boot-chain set does.
    func descriptor(patched: Bool = true, restorable: Bool = true) -> FirmwarePipeline.ComponentDescriptor {
        FirmwarePipeline.ComponentDescriptor(
            name: "iBSS",
            inRestoreDir: true,
            searchPatterns: ["Firmware/dfu/iBSS.im4p"],
            patcherFactories: patched ? [{ data, _ in OnceOnlyBytePatcher(data: data) }] : [],
            restorable: restorable,
        )
    }
}

// MARK: - Tests

struct FirmwarePipelineOriginalsTests {
    @Test(arguments: [VPhoneGuestDevice.appleTV14_1, .appleTV18_1])
    func `patch discovery preserves each OTA board over the HD restore manifest`(device: VPhoneGuestDevice) throws {
        let vm = try FakeVM()
        defer { vm.remove() }
        let manifest: [String: Any] = [
            "SupportedProductTypes": ["AppleTV5,3"],
            "ProductVersion": "26.6",
            "ProductBuildVersion": "23L773",
        ]
        try PropertyListSerialization.data(fromPropertyList: manifest, format: .xml, options: 0)
            .write(to: vm.restoreDir.appendingPathComponent("iPhone-BuildManifest.plist"))
        try VPhoneVirtualMachineManifest.newVM().updating(guestDevice: device)
            .write(to: vm.root.appendingPathComponent("config.plist"))
        #expect(vm.pipeline().readGuestDevice(vm.restoreDir) == device)
        let ota = ["ProductVersion": "27.2", "ProductBuildVersion": "24K120"]
        try PropertyListSerialization.data(fromPropertyList: ota, format: .xml, options: 0)
            .write(to: vm.restoreDir.appendingPathComponent(FirmwarePipeline.otaVersionFileName))
        #expect(FirmwarePipeline.readBaseProductVersion(vm.restoreDir) == "27.2")
        // An IPSW-backed board still follows the manifest when it disagrees.
        try VPhoneVirtualMachineManifest.newVM().updating(guestDevice: .iPad16_1)
            .write(to: vm.root.appendingPathComponent("config.plist"))
        #expect(vm.pipeline().readGuestDevice(vm.restoreDir) == .appleTV5_3)
    }

    @Test func `patching twice succeeds and lands on the same bytes`() throws {
        let vm = try FakeVM()
        defer { vm.remove() }
        let pipeline = vm.pipeline()

        let first = try pipeline.patchComponents([vm.descriptor()], restoreDir: vm.restoreDir, plan: nil)
        let afterFirst = vm.componentBytes
        #expect(first.count == 1)
        #expect(afterFirst == Data([0xAA, 0x11, 0x22]))
        #expect(FileManager.default.fileExists(atPath: vm.stashURL.path))
        #expect(try Data(contentsOf: vm.stashURL) == Data([0x00, 0x11, 0x22]))

        // The run that used to die with `Patch site not found`.
        let second = try pipeline.patchComponents([vm.descriptor()], restoreDir: vm.restoreDir, plan: nil)
        #expect(second.map(\.patchID) == first.map(\.patchID))
        #expect(vm.componentBytes == afterFirst)

        let third = try pipeline.patchComponents([vm.descriptor()], restoreDir: vm.restoreDir, plan: nil)
        #expect(third.count == 1)
        #expect(vm.componentBytes == afterFirst)
    }

    @Test func `without an original the second run still fails`() throws {
        // Not a test of the old code: the same harness, with `restorable` off, is
        // how Filesystem and Manifest still behave, and it pins what the stash is
        // actually buying.
        let vm = try FakeVM()
        defer { vm.remove() }
        let pipeline = vm.pipeline()
        let descriptor = vm.descriptor(restorable: false)

        _ = try pipeline.patchComponents([descriptor], restoreDir: vm.restoreDir, plan: nil)
        #expect(!FileManager.default.fileExists(atPath: vm.stashURL.path))

        #expect(throws: PatcherError.self) {
            _ = try pipeline.patchComponents([descriptor], restoreDir: vm.restoreDir, plan: nil)
        }
    }

    @Test func `dropping the whole set puts the unpatched image back`() throws {
        let vm = try FakeVM()
        defer { vm.remove() }
        let pipeline = vm.pipeline()

        _ = try pipeline.patchComponents([vm.descriptor()], restoreDir: vm.restoreDir, plan: nil)
        #expect(vm.componentBytes == Data([0xAA, 0x11, 0x22]))

        // The preset no longer names this component's patch set, so it builds no
        // patchers at all. Before the originals existed this silently left the
        // previous run's patches in the firmware.
        let records = try pipeline.patchComponents(
            [vm.descriptor(patched: false)],
            restoreDir: vm.restoreDir,
            plan: nil,
        )
        #expect(records.isEmpty)
        #expect(vm.componentBytes == Data([0x00, 0x11, 0x22]))
    }

    @Test func `a VM patched by a build that kept no original says how to recover`() throws {
        let vm = try FakeVM()
        defer { vm.remove() }
        let pipeline = vm.pipeline()

        // What an older vphone-cli left behind: a patched file and no stash.
        try Data([0xAA, 0x11, 0x22]).write(to: vm.componentURL)

        let error = #expect(throws: PatcherError.self) {
            _ = try pipeline.patchComponents([vm.descriptor()], restoreDir: vm.restoreDir, plan: nil)
        }
        #expect(error?.description.contains("fw prepare") == true)
        // The cause as well: the file can be as shipped, with no place for a patch.
        #expect(error?.description.contains("no patches found") == true)

        // The patched bytes must not have been adopted as the original, or every
        // later run would patch from them and fail the same way for ever.
        #expect(!FileManager.default.fileExists(atPath: vm.stashURL.path))
        #expect(vm.componentBytes == Data([0xAA, 0x11, 0x22]))
    }

    /// A mix left where the shipped kernel was would be the next run's original,
    /// and `cfw update-kernel` would mix it again.
    @Test func `the shipped file comes back when the patches of its stand-in fail`() throws {
        let vm = try FakeVM()
        defer { vm.remove() }
        var descriptor = vm.descriptor()
        descriptor.replacement = {
            (Data([0xAA, 0x33]), [PatchRecord(
                patchID: "test-stand-in",
                component: "iBSS",
                fileOffset: 0,
                originalBytes: Data([0x00]),
                patchedBytes: Data([0xAA]),
                description: "",
            )])
        }

        let error = #expect(throws: PatcherError.self) {
            _ = try vm.pipeline().patchComponents([descriptor], restoreDir: vm.restoreDir, plan: nil)
        }
        #expect(error?.description.contains("fw prepare") == false)
        #expect(vm.componentBytes == Data([0x00, 0x11, 0x22]))
    }

    @Test func `the stash never claims a file outside the VM directory or itself`() throws {
        let vm = try FakeVM()
        defer { vm.remove() }
        let pipeline = vm.pipeline()

        #expect(pipeline.originalURL(for: vm.componentURL)?.path == vm.stashURL.path)
        #expect(pipeline.originalURL(for: URL(fileURLWithPath: "/tmp/elsewhere.im4p")) == nil)
        #expect(pipeline.originalURL(for: vm.root) == nil)
        #expect(pipeline.originalURL(for: vm.stashURL) == nil)
    }

    @Test func `only the two whole-tree components opt out of keeping an original`() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
        let pipeline = FirmwarePipeline(vmDirectory: root, variant: .jb, verbose: false)
        let components = try pipeline.buildComponentList(restoreDir: root, iOSBase: VPhoneVersion("26.6.2"))

        let notRestorable = components.filter { !$0.restorable }.map(\.name).sorted()
        #expect(notRestorable == ["Filesystem", "Manifest"])
    }

    @Test func `parallel failure discards newly created stashes for unwritten later components`() throws {
        let vm = try FakeVM()
        defer { vm.remove() }
        let secondURL = vm.restoreDir.appendingPathComponent("Firmware/dfu/iBEC.im4p")
        try Data([0x00, 0x33, 0x44]).write(to: secondURL)
        // Corrupt the first file so it has no patch site and triggers a parallel failure.
        try Data([0xAA, 0x11, 0x22]).write(to: vm.componentURL)

        let secondDescriptor = FirmwarePipeline.ComponentDescriptor(
            name: "iBEC",
            inRestoreDir: true,
            searchPatterns: ["Firmware/dfu/iBEC.im4p"],
            patcherFactories: [{ data, _ in OnceOnlyBytePatcher(data: data) }],
            restorable: true,
        )
        let secondStash = vm.root
            .appendingPathComponent(FirmwarePipeline.originalsDirectoryName)
            .appendingPathComponent("iPhone17,3_26.6.2_23G90_Restore/Firmware/dfu/iBEC.im4p")

        #expect(throws: PatcherError.self) {
            _ = try vm.pipeline().patchComponents(
                [vm.descriptor(), secondDescriptor],
                restoreDir: vm.restoreDir,
                plan: nil,
            )
        }
        #expect(!FileManager.default.fileExists(atPath: vm.stashURL.path))
        #expect(!FileManager.default.fileExists(atPath: secondStash.path))
        #expect(try Data(contentsOf: secondURL) == Data([0x00, 0x33, 0x44]))
    }

    @Test func `serialGroup runs dependent components in order while other groups run concurrently`() throws {
        final class SharedSealContext: @unchecked Sendable {
            var digest: UInt8?
        }
        final class ProducerPatcher: Patcher {
            let component = "RestoreRamDisk"
            let verbose = false
            let context: SharedSealContext
            init(context: SharedSealContext) { self.context = context }
            func findAll() throws -> [PatchRecord] {
                // Simulate slower ramdisk mount/edit so an ungrouped consumer would race ahead.
                Thread.sleep(forTimeInterval: 0.05)
                context.digest = 0x55
                return [
                    PatchRecord(
                        patchID: "test-seal-producer",
                        component: component,
                        fileOffset: 0,
                        originalBytes: Data([0x00]),
                        patchedBytes: Data([0x55]),
                        description: "produce shared digest",
                    ),
                ]
            }
            func apply() throws -> Int { 1 }
        }
        final class ConsumerPatcher: Patcher {
            let component = "RestoreTrustCache"
            let verbose = false
            let context: SharedSealContext
            init(context: SharedSealContext) { self.context = context }
            func findAll() throws -> [PatchRecord] {
                guard let digest = context.digest else {
                    throw PatcherError.patchSiteNotFound("consumer ran before producer set digest")
                }
                return [
                    PatchRecord(
                        patchID: "test-seal-consumer",
                        component: component,
                        fileOffset: 0,
                        originalBytes: Data([0x00]),
                        patchedBytes: Data([digest]),
                        description: "consume shared digest",
                    ),
                ]
            }
            func apply() throws -> Int { 1 }
        }

        let vm = try FakeVM()
        defer { vm.remove() }
        let ramdiskURL = vm.restoreDir.appendingPathComponent("Firmware/dfu/ramdisk.dmg")
        let trustCacheURL = vm.restoreDir.appendingPathComponent("Firmware/dfu/trustcache.im4p")
        try Data([0x00, 0x01]).write(to: ramdiskURL)
        try Data([0x00, 0x02]).write(to: trustCacheURL)

        let context = SharedSealContext()
        let producer = FirmwarePipeline.ComponentDescriptor(
            name: "RestoreRamDisk",
            inRestoreDir: true,
            searchPatterns: ["Firmware/dfu/ramdisk.dmg"],
            patcherFactories: [{ _, _ in ProducerPatcher(context: context) }],
            restorable: true,
            serialGroup: "restore-ramdisk-seal",
        )
        let consumer = FirmwarePipeline.ComponentDescriptor(
            name: "RestoreTrustCache",
            inRestoreDir: true,
            searchPatterns: ["Firmware/dfu/trustcache.im4p"],
            patcherFactories: [{ _, _ in ConsumerPatcher(context: context) }],
            restorable: true,
            serialGroup: "restore-ramdisk-seal",
        )

        // Include vm.descriptor() as a second independent group so concurrentPerform executes.
        let records = try vm.pipeline().patchComponents(
            [vm.descriptor(), producer, consumer],
            restoreDir: vm.restoreDir,
            plan: nil,
        )
        #expect(records.map(\.patchID) == ["test-once", "test-seal-producer", "test-seal-consumer"])
        #expect(try Data(contentsOf: ramdiskURL) == Data([0x55, 0x01]))
        #expect(try Data(contentsOf: trustCacheURL) == Data([0x55, 0x02]))
    }
}
