@testable import FirmwarePatcher
import Foundation
import Img4tool
import Testing
import VPhonePatchKit

@Suite("Restore ramdisk APFS seal compatibility")
struct RestoreRamDiskSealPatcherTests {
    @Test(arguments: [UInt32(1), UInt32(0x106)])
    func `hash type comes from the manifest-selected SystemVolume IM4P`(_ hashType: UInt32) throws {
        let root = try rootHashFixture(hashType: hashType)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try RestoreRamDiskSealPatcher.systemVolumeHashType(in: root) == hashType)
    }

    /// An unknown type is no reason to stop before the restore tool was looked at.
    @Test
    func `an unknown hash type of the SystemVolume is left to the tool`() throws {
        let root = try rootHashFixture(hashType: 0x107, digestLength: 48)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try RestoreRamDiskSealPatcher.systemVolumeHashType(in: root) == 0x107)
        let iOSBase = VPhoneVersion("27.3"), cloudOS = VPhoneVersion("27.2")
        let pipeline = FirmwarePipeline(
            vmDirectory: root, variant: .jb, verbose: false, preset: FirmwarePatchSetCatalog.standardPreset,
        )
        let plan = try #require(try pipeline.resolvePlan(iOSBase: iOSBase, cloudOS: cloudOS))
        try pipeline.resolveFirmwareApplicability(restoreDir: root, iOSBase: iOSBase, cloudOS: cloudOS, plan: plan)
        #expect(!pipeline.notApplicablePatches.contains(RestoreRamDiskSealPatcher.patchIdentifier))
    }

    @Test(arguments: [
        (0, 0x106, nil), (0, 0x107, nil), (0x106, 0x106, nil), (0x107, 0x107, nil), (1, 0x106, 0x106),
    ] as [(UInt32, UInt32, UInt32?)])
    func `the tool changes only when it seals with another hash`(tool: UInt32, image: UInt32, new: UInt32?) throws {
        #expect(try RestoreRamDiskSealPatcher.newHashType(tool: tool, image: image) == new)
    }

    /// The volume would fail its root hash authentication, so the run ends and names both.
    @Test(arguments: [(1, 0x107), (0x106, 0x107)] as [(UInt32, UInt32)])
    func `a hash the tool is not known to make ends the run`(tool: UInt32, image: UInt32) throws {
        let error = #expect(throws: PatcherError.self) {
            _ = try RestoreRamDiskSealPatcher.newHashType(tool: tool, image: image)
        }
        let text = "\(try #require(error))"
        #expect(text.contains("0x107") && text.contains("0x\(String(tool, radix: 16))"))
    }

    @Test
    func `root hash digest length must match the known format`() throws {
        let root = try rootHashFixture(hashType: 1, digestLength: 16)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(throws: PatcherError.self) {
            _ = try RestoreRamDiskSealPatcher.systemVolumeHashType(in: root)
        }
    }

    /// The hash type of the image decides, whatever the versions are.
    @Test(arguments: [UInt32(1), UInt32(0x106)], [("27.0.1", "26.4"), ("27.2", "27.2"), ("28.0", "26.6")])
    func `root hash metadata changes applicability without rewriting the plan`(_ hashType: UInt32, versions: (String, String)) throws {
        let root = try rootHashFixture(hashType: hashType)
        defer { try? FileManager.default.removeItem(at: root) }
        let iOSBase = VPhoneVersion(versions.0), cloudOS = VPhoneVersion(versions.1)
        let pipeline = FirmwarePipeline(
            vmDirectory: root,
            variant: .jb,
            verbose: false,
            preset: FirmwarePatchSetCatalog.standardPreset,
        )
        let plan = try #require(try pipeline.resolvePlan(iOSBase: iOSBase, cloudOS: cloudOS))
        try pipeline.resolveFirmwareApplicability(restoreDir: root, iOSBase: iOSBase, cloudOS: cloudOS, plan: plan)
        let identifier = RestoreRamDiskSealPatcher.patchIdentifier
        #expect(plan.isEnabled(identifier))
        #expect(pipeline.notApplicablePatches.contains(identifier) == (hashType == 1))
        let components = try pipeline.buildComponentList(
            restoreDir: root,
            iOSBase: iOSBase,
            plan: plan,
            gate: VPhonePatchGate(plan: plan),
        )
        let count = components
            .filter { $0.name == "RestoreRamDisk" || $0.name == "RestoreTrustCache" }
            .reduce(0) { $0 + $1.patcherFactories.count }
        #expect(count == (hashType == 0x106 ? 2 : 0))
    }

    // MARK: - The tool

    /// `apfs_sealvolume` as far as the locator reads it: the copy of the default
    /// options onto the stack, the option string, and in 27.2's tool the code that
    /// takes a hash type that is still zero from the image's digest database.
    private func sealTool(hashType: UInt32, takesTypeOfImage: Bool) throws -> Data {
        let base: UInt64 = 0x1_0000_0000
        let code = 0x1000, strings = 0x2000, constants = 0x4000, end = 0x5000
        var image = Data(count: end)
        func put(_ data: Data, at offset: Int) { image.replaceSubrange(offset ..< offset + data.count, with: data) }
        func address(_ register: UInt32, of target: Int, at offset: Int) throws -> Data {
            try #require(ARM64Encoder.encodeADRP(rd: register, pc: UInt64(offset), target: UInt64(target)))
                + #require(ARM64Encoder.encodeAddImm12(rd: register, rn: register, imm12: UInt32(target & 0xFFF)))
        }

        var header = Data()
        func append(_ words: UInt32...) { words.forEach { header.append(ARM64.encodeU32($0)) } }
        func append(_ values: UInt64...) { values.forEach { append(UInt32(truncatingIfNeeded: $0), UInt32($0 >> 32)) } }
        func append(name: String) { header.append(Data(name.utf8) + Data(count: 16 - name.utf8.count)) }
        func segment(_ name: String, from start: Int, to stop: Int, sections: [(name: String, start: Int, size: Int)]) {
            append(0x19, UInt32(72 + 80 * sections.count))
            append(name: name)
            append(base + UInt64(start), UInt64(stop - start), UInt64(start), UInt64(stop - start))
            append(5, 5, UInt32(sections.count), 0)
            for section in sections {
                append(name: section.name)
                append(name: name)
                append(base + UInt64(section.start), UInt64(section.size))
                append(UInt32(section.start), 2, 0, 0, 0, 0, 0, 0)
            }
        }
        append(0xFEED_FACF, 0x0100_000C, 0, 2, 2, UInt32(72 * 2 + 80 * 3), 0, 0)
        segment("__TEXT", from: 0, to: constants, sections: [("__text", code, 0x100), ("__cstring", strings, 0x100)])
        segment("__DATA_CONST", from: constants, to: end, sections: [("__const", constants, 0x100)])
        put(header, at: 0)

        let options = strings + 0x40
        put(Data("sha256\0sha3_256_4k\0".utf8), at: strings)
        put(Data("cynfhvds:o:pH:F:t:TM:R:V:I:D:PU:u:SfrE:XxLam".utf8), at: options)
        put(ARM64.encodeU32(hashType), at: constants + 24)

        // The words of cloudOS 27.2's tool.
        var function = ARM64.encodeU32(0x9103_0274) // add x20, x19, #0xc0
        function += try address(8, of: constants, at: code + function.count)
        for word: UInt32 in [
            0xAD41_0500, 0xAD0E_8680, // ldp q0, q1, [x8, #0x20] ; stp q0, q1, [x20, #0x1d0]
            0xAD42_0500, 0xAD0F_8680, // ldp q0, q1, [x8, #0x40] ; stp q0, q1, [x20, #0x1f0]
            0xAD40_0500, 0xAD0D_8680, // ldp q0, q1, [x8] ; stp q0, q1, [x20, #0x1b0]
        ] {
            function += ARM64.encodeU32(word)
        }
        function += try address(2, of: options, at: code + function.count)
        if takesTypeOfImage {
            for word: UInt32 in [
                0xB942_8A68, // ldr w8, [x19, #0x288]
                0x3500_0068, // cbnz w8, .+12
                0xB940_C268, // ldr w8, [x19, #0xc0]
                0xB902_8A68, // str w8, [x19, #0x288]
            ] {
                function += ARM64.encodeU32(word)
            }
        }
        put(function + ARM64.ret, at: code)
        return image
    }

    @Test(arguments: [(1, false), (0x106, false), (0, true)] as [(UInt32, Bool)])
    func `the default hash type is found in the options template`(hashType: UInt32, takesTypeOfImage: Bool) throws {
        let tool = try sealTool(hashType: hashType, takesTypeOfImage: takesTypeOfImage)
        #expect(try RestoreRamDiskSealPatcher.locateHashTypeField(in: tool) == 0x4000 + 24)
    }

    /// Zero is no hash type. It means "as the image says" only in a tool that reads it.
    @Test(arguments: [0, 0xAAAA_AAAA] as [UInt32])
    func `a template without a hash type is refused`(hashType: UInt32) throws {
        let tool = try sealTool(hashType: hashType, takesTypeOfImage: hashType != 0)
        #expect(throws: PatcherError.self) { try RestoreRamDiskSealPatcher.locateHashTypeField(in: tool) }
    }

    /// A restore tool that uses the hash itself keeps its cdhash, and the trust cache
    /// the one it lists.
    @Test
    func `a tool that uses the hash itself leaves the trust cache as it is`() throws {
        let cache = Data(repeating: 0x5A, count: 64)
        let context = RestoreRamDiskSealPatchContext(imageHashType: RestoreRamDiskSealPatcher.sha3_256_4KType)
        #expect(throws: (any Error).self) {
            _ = try RestoreTrustCacheSealPatcher(data: cache, context: context, verbose: false).findAll()
        }
        context.isInPlace = true
        let patcher = RestoreTrustCacheSealPatcher(data: cache, context: context, verbose: false)
        #expect(try patcher.findAll().isEmpty)
        #expect(patcher.patchedData == cache)
    }

    @Test
    func `v1 trust cache replacement stays sorted and preserves metadata`() throws {
        let oldHash = Data(repeating: 0x20, count: 20)
        let newHash = Data(repeating: 0x05, count: 20)
        let low = Data(repeating: 0x10, count: 20)
        let high = Data(repeating: 0x30, count: 20)

        var cache = Data()
        append(UInt32(1), to: &cache)
        cache.append(Data(repeating: 0xAB, count: 16))
        append(UInt32(3), to: &cache)
        cache.append(entry(low, hashType: 2, flags: 1))
        cache.append(entry(oldHash, hashType: 2, flags: 7))
        cache.append(entry(high, hashType: 2, flags: 3))

        let result = try RestoreTrustCacheSealPatcher.replacingCDHash(
            in: cache,
            from: oldHash,
            to: newHash,
        )
        #expect(result.changedRange == 24 ..< 24 + 44)
        #expect(result.data.prefix(24) == cache.prefix(24))
        #expect(cache[result.changedRange] != result.data[result.changedRange])

        let entries = (0 ..< 3).map { index in
            Data(result.data[24 + index * 22 ..< 24 + (index + 1) * 22])
        }
        #expect(entries.map { Data($0.prefix(20)) } == [newHash, low, high])
        #expect(entries[0].suffix(2) == Data([2, 7]))
        #expect(entries[1].suffix(2) == Data([2, 1]))
        #expect(entries[2].suffix(2) == Data([2, 3]))
    }

    @Test
    func `v1 trust cache requires exactly one old cdhash`() throws {
        let oldHash = Data(repeating: 0x20, count: 20)
        let newHash = Data(repeating: 0x21, count: 20)
        var cache = Data()
        append(UInt32(1), to: &cache)
        cache.append(Data(repeating: 0, count: 16))
        append(UInt32(1), to: &cache)
        cache.append(entry(Data(repeating: 0x10, count: 20), hashType: 2, flags: 0))

        #expect(throws: (any Error).self) {
            try RestoreTrustCacheSealPatcher.replacingCDHash(in: cache, from: oldHash, to: newHash)
        }
    }

    private func entry(_ hash: Data, hashType: UInt8, flags: UInt8) -> Data {
        var result = hash
        result.append(hashType)
        result.append(flags)
        return result
    }

    private func append(_ value: UInt32, to data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    private func rootHashFixture(hashType: UInt32, digestLength: UInt32 = 32) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vphone-root-hash-test-\(UUID().uuidString)", isDirectory: true)
        try RestoreTreeFixture.write(to: root, hashType: hashType, digestLength: digestLength)
        return root
    }
}

/// What the pipeline reads of a restore tree before it picks patches: the manifest and
/// the root hash of the system volume.
enum RestoreTreeFixture {
    static func write(to root: URL, hashType: UInt32 = 1, digestLength: UInt32 = 32) throws {
        let path = "Firmware/selected.root_hash"
        let file = root.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var payload = Data(repeating: 0, count: 208)
        payload.replaceSubrange(8 ..< 12, with: withUnsafeBytes(of: hashType.littleEndian) { Data($0) })
        payload.replaceSubrange(12 ..< 16, with: withUnsafeBytes(of: digestLength.littleEndian) { Data($0) })
        try IM4P(fourcc: "isys", description: "0", payload: payload).data.write(to: file)
        var decoy = payload
        let other: UInt32 = hashType == 1 ? 0x106 : 1
        decoy.replaceSubrange(8 ..< 12, with: withUnsafeBytes(of: other.littleEndian) { Data($0) })
        try IM4P(fourcc: "isys", description: "0", payload: decoy).data
            .write(to: root.appending(path: "Firmware/decoy.root_hash"))
        let manifest: [String: Any] = [
            "BuildIdentities": [[
                "Manifest": [
                    "SystemVolume": ["Info": ["Path": path]],
                    "RestoreRamDisk": ["Info": ["Path": "Firmware/ramdisk.dmg"]],
                    "RestoreTrustCache": ["Info": ["Path": "Firmware/trustcache.im4p"]],
                ],
            ]],
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: manifest, format: .xml, options: 0)
        try data.write(to: root.appending(path: "BuildManifest.plist"))
    }
}
