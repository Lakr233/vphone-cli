import Foundation
import MachO
import Testing
@testable import VPhoneSign

/// The Apple-shaped ad-hoc signature, the escape hatch, and what happens to a
/// file that is not a Mach-O.
@Suite("Signature styles and failure")
struct VPhoneSignStyleTests {
    /// `codesign --verify` rejects ldid's ad-hoc output — no ad-hoc flag, no
    /// CMS blob — and rejects this signer's `.ldid` output for the same two
    /// reasons, which is the point. `.appleAdHoc` is the shape it accepts,
    /// kept for anything that has to satisfy the host rather than the guest.
    @Test
    func `the Apple ad-hoc style passes codesign --verify`() throws {
        let codesign = URL(fileURLWithPath: "/usr/bin/codesign")
        for source in try VPhoneSignFixtures.fixtures {
            let directory = try VPhoneSignFixtures.temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let name = source.lastPathComponent
            let file = try VPhoneSignFixtures.sign(source, in: directory, style: .appleAdHoc)

            let result = try VPhoneSignFixtures.run(codesign, ["--verify", "-vvv", file.path])
            #expect(result.status == 0, "\(name): \(result.error)")
            #expect(result.error.contains("valid on disk"), "\(name): \(result.error)")
        }
    }

    @Test
    func `the Apple ad-hoc style sets the flag and writes the empty wrapper`() throws {
        let directory = try VPhoneSignFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try VPhoneSignFixtures.sign(
            VPhoneSignFixtures.url("hello-arm64"),
            in: directory,
            style: .appleAdHoc,
        )

        for slice in try VPhoneSignBlobs(fileAt: file).slices {
            let directoryBlob = try #require(slice[0])
            // CodeDirectory.flags is the fourth big-endian word
            let flags = UInt32(bigEndian: directoryBlob.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self)
            })
            #expect(flags == 0x2, "the ad-hoc flag is not set")
            #expect(slice[0x10000]?.count == 8, "the empty CMS wrapper is missing")
            #expect(slice[2]?.count == 12, "the requirements blob is not empty")
            #expect(slice[0x1000] == nil, "an Apple ad-hoc signature has one CodeDirectory")
        }
    }

    @Test
    func `a file spanning write chunks retains every byte and its permissions`() throws {
        let manager = FileManager.default
        let directory = try VPhoneSignFixtures.temporaryDirectory()
        defer { try? manager.removeItem(at: directory) }
        let source = directory.appendingPathComponent("large.c")
        let file = directory.appendingPathComponent("large.dylib")
        // Generate the payload at test time instead of committing a large fixture.
        try """
        __attribute__((used)) const unsigned char payload[16 * 1024 * 1024 + 123] = {
            [0] = 0x5a, [16 * 1024 * 1024] = 0xa5
        };
        """.write(to: source, atomically: true, encoding: .utf8)
        let build = try VPhoneSignFixtures.run(
            URL(fileURLWithPath: "/usr/bin/xcrun"),
            ["clang", "-arch", "arm64", "-dynamiclib", source.path, "-o", file.path],
        )
        try #require(build.status == 0, "\(build.error)")
        try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: file.path)

        let signed = try VPhoneSigner.sign(
            fileAt: file,
            options: .init(identifier: "large", style: .appleAdHoc),
        )
        #expect(signed.count > 16 * 1024 * 1024)
        #expect(signed.count % (16 * 1024 * 1024) != 0, "the final write must be a partial chunk")
        #expect(try Data(contentsOf: file) == signed)
        let attributes = try manager.attributesOfItem(atPath: file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o555)
        #expect(try manager.contentsOfDirectory(atPath: directory.path).sorted() == ["large.c", "large.dylib"])
        let verification = try VPhoneSignFixtures.run(
            URL(fileURLWithPath: "/usr/bin/codesign"),
            ["--verify", "-vvv", file.path],
        )
        #expect(verification.status == 0, "\(verification.error)")
    }

    // MARK: - Refusing rather than corrupting

    @Test
    func `a file that is not a Mach-O is refused`() throws {
        let directory = try VPhoneSignFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("script.sh")
        try Data("#!/bin/sh\necho hello\n".utf8).write(to: file)
        #expect(throws: VPhoneSignError.self) {
            try VPhoneSigner.sign(fileAt: file, options: .init(identifier: "script.sh"))
        }
        // and it is still the file it was
        #expect(try Data(contentsOf: file) == Data("#!/bin/sh\necho hello\n".utf8))
    }

    @Test
    func `a truncated Mach-O is refused rather than signed over garbage`() throws {
        let whole = try Data(contentsOf: VPhoneSignFixtures.url("hello-arm64"))
        #expect(throws: VPhoneSignError.self) {
            _ = try VPhoneSigner.sign(whole.prefix(whole.count / 3), options: .init(identifier: "x"))
        }
    }

    /// A Java class file opens with the four bytes of a fat Mach-O. Reading
    /// the next two as an architecture count is how a signer ends up writing
    /// over something it does not understand.
    @Test
    func `something that only starts like a fat Mach-O is refused`() throws {
        var file = Data([0xCA, 0xFE, 0xBA, 0xBE, 0x00, 0x00, 0x00, 0x41])
        file.append(Data(count: 512))
        #expect(throws: VPhoneSignError.self) {
            _ = try VPhoneSigner.sign(file, options: .init(identifier: "x"))
        }
    }

    /// `VPhoneMachOImage.armCPUTypes` is ARM only, deliberately: page size,
    /// the `__LINKEDIT` alignment and the deployment-target load commands all
    /// differ on x86, and nothing here exercises any of it. Signing such a
    /// slice on a guess is worse than saying so — and this is the rule that
    /// took the old corpus of fat system binaries out of this suite, so it is
    /// worth one test of its own.
    @Test
    func `an x86_64 slice is refused rather than signed on a guess`() throws {
        // MH_MAGIC_64, CPU_TYPE_X86_64, CPU_SUBTYPE_X86_64_ALL, MH_EXECUTE,
        // then ncmds/sizeofcmds/flags/reserved, all zero
        var header = Data()
        for word: UInt32 in [0xFEED_FACF, 0x0100_0007, 0x0000_0003, 0x0000_0002, 0, 0, 0, 0] {
            withUnsafeBytes(of: word.littleEndian) { header.append(contentsOf: $0) }
        }
        #expect(throws: VPhoneSignError.self) {
            _ = try VPhoneSigner.sign(header, options: .init(identifier: "x"))
        }
    }

    /// `sign(_:options:)` takes any `Data`, and a slice of one keeps its
    /// parent's indices. Every offset in the signer counts from the start of
    /// the file, so a slice that starts anywhere else has to be handled
    /// before the first byte is read.
    @Test
    func `a Data slice that does not start at zero signs the same as a copy`() throws {
        let whole = try Data(contentsOf: VPhoneSignFixtures.url("hello-arm64"))
        let padded = Data(count: 7) + whole
        let slice = padded[7...]
        #expect(slice.startIndex == 7, "the slice was rebased, so this proves nothing")
        let fromSlice = try VPhoneSigner.sign(slice, options: .init(identifier: "x"))
        let fromCopy = try VPhoneSigner.sign(whole, options: .init(identifier: "x"))
        #expect(fromSlice == fromCopy)
    }

    @Test
    func `directories and symbolic links are rejected before signing`() throws {
        let manager = FileManager.default
        let directory = try VPhoneSignFixtures.temporaryDirectory()
        defer { try? manager.removeItem(at: directory) }
        let file = try VPhoneSignFixtures.copy(VPhoneSignFixtures.url("hello-arm64"), into: directory, as: "binary")
        let original = try Data(contentsOf: file)
        let link = directory.appendingPathComponent("link")
        try manager.createSymbolicLink(at: link, withDestinationURL: file)

        #expect(throws: POSIXError(.EINVAL)) { try VPhoneSigner.sign(fileAt: directory) }
        #expect(throws: POSIXError(.ELOOP)) { try VPhoneSigner.sign(fileAt: link) }
        #expect(try manager.destinationOfSymbolicLink(atPath: link.path) == file.path)
        #expect(try Data(contentsOf: file) == original)
        #expect(try manager.contentsOfDirectory(atPath: directory.path).sorted() == ["binary", "link"])
    }

    @Test
    func `a FIFO is rejected without waiting for a writer`() throws {
        let directory = try VPhoneSignFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fifo = directory.appendingPathComponent("pipe")
        try #require(mkfifo(fifo.path, 0o600) == 0)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { done.signal() }
            #expect(throws: POSIXError(.EINVAL)) { try VPhoneSigner.sign(fileAt: fifo) }
        }
        if done.wait(timeout: .now() + 3) == .timedOut {
            Issue.record("signing blocked while opening or reading the FIFO")
            // Release a blocking reader even when testing a regressed implementation.
            let writer = open(fifo.path, O_WRONLY | O_NONBLOCK)
            if writer >= 0 { close(writer) }
            _ = done.wait(timeout: .now() + 3)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["pipe"])
    }

    @Test
    func `failed rename removes only the temporary created by this signing operation`() throws {
        let manager = FileManager.default
        let directory = try VPhoneSignFixtures.temporaryDirectory()
        defer { try? manager.removeItem(at: directory) }
        let file = try VPhoneSignFixtures.copy(VPhoneSignFixtures.url("hello-arm64"), into: directory, as: "binary")
        let original = try Data(contentsOf: file)
        let saved = directory.appendingPathComponent("original")
        let sibling = directory.appendingPathComponent(".vphonesign.keep")
        let sentinel = Data("unrelated".utf8)
        try sentinel.write(to: sibling)
        // Change the destination after the signer reads the source. A regular
        // file cannot be renamed over a directory, even when running as root.
        let identity = FakeCMSIdentity {
            let manager = FileManager.default
            if !manager.fileExists(atPath: saved.path) {
                try manager.moveItem(at: file, to: saved)
                try manager.createDirectory(at: file, withIntermediateDirectories: false)
            }
        }
        do {
            try VPhoneSigner.sign(fileAt: file, options: .init(style: .ldid, identity: identity))
            Issue.record("rename unexpectedly succeeded")
        } catch VPhoneSignError.signingFailed(let reason) {
            #expect(reason.hasPrefix("cannot replace \(file.path):"))
        }
        #expect(try Data(contentsOf: saved) == original)
        #expect(try Data(contentsOf: sibling) == sentinel)
        #expect(try manager.contentsOfDirectory(atPath: file.path).isEmpty)
        #expect(try manager.contentsOfDirectory(atPath: directory.path).sorted() == [".vphonesign.keep", "binary", "original"])
    }

    /// Signing a read-only file is the normal case, not the exception:
    /// everything unpacked out of an IPSW is mode 444, and the whole CFW
    /// pipeline signs those in place.
    @Test
    func `a read-only file is signed and keeps its mode`() throws {
        let directory = try VPhoneSignFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // not through the shared helper: the mode has to be set between the
        // copy and the signature
        let file = try VPhoneSignFixtures.copy(
            VPhoneSignFixtures.url("hello-arm64"),
            into: directory,
            as: "binary",
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
        let before = try FileManager.default.attributesOfItem(atPath: file.path)

        try VPhoneSigner.sign(fileAt: file, options: .init(identifier: "binary"))
        let after = try FileManager.default.attributesOfItem(atPath: file.path)
        let mode = after[.posixPermissions] as? NSNumber
        #expect(mode?.int16Value == 0o444)
        for key in [FileAttributeKey.ownerAccountID, .groupOwnerAccountID] {
            #expect(try #require(after[key] as? NSNumber) == #require(before[key] as? NSNumber))
        }
        #expect(try VPhoneSignBlobs(fileAt: file).slices.allSatisfy { $0[0] != nil })
        // nothing left beside it
        let left = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(left == ["binary"], "a temporary was left behind: \(left)")
    }

    @Test
    func `signing a long filename leaves unrelated siblings alone`() throws {
        let directory = try VPhoneSignFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let name = String(repeating: "a", count: 220)
        let file = try VPhoneSignFixtures.copy(VPhoneSignFixtures.url("hello-arm64"), into: directory, as: name)
        let sibling = directory.appendingPathComponent(".\(name).vphonesign")
        let contents = Data("existing sibling".utf8)
        try contents.write(to: sibling)

        try VPhoneSigner.sign(fileAt: file)

        #expect(try Data(contentsOf: sibling) == contents)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() == [sibling.lastPathComponent, name])
    }

    @Test
    func `concurrent signers each publish a complete file`() async throws {
        let directory = try VPhoneSignFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try VPhoneSignFixtures.copy(VPhoneSignFixtures.url("hello-arm64"), into: directory, as: "binary")
        let results = try await withThrowingTaskGroup(of: Data.self) { group in
            for i in 0 ..< 8 {
                group.addTask { try VPhoneSigner.sign(fileAt: file, options: .init(identifier: "candidate-\(i)")) }
            }
            var results: [Data] = []
            for try await signed in group { results.append(signed) }
            return results
        }
        #expect(Set(results).count == 8)
        #expect(try results.contains(Data(contentsOf: file)))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["binary"])
    }

    // MARK: - RootHide library upgrades

    @Test(arguments: [false, true])
    func `upgrading a universal library preserves the CMS slice and the other slice's identifier`(
        cmsFirst: Bool,
    ) throws {
        let dylib = try Data(contentsOf: VPhoneSignFixtures.url("hello-dylib"))
        var arm64e = dylib
        arm64e.storeLittleEndian(UInt32(CPU_SUBTYPE_ARM64E), at: 8)
        let cms = try VPhoneSigner.sign(
            arm64e, options: .init(identifier: "com.example.cms", identity: FakeCMSIdentity()),
        )
        let entitlements = try PropertyListSerialization.data(
            fromPropertyList: ["com.example.fixture": true], format: .xml, options: 0,
        )
        let ldid = try VPhoneSigner.sign(
            dylib, options: .init(identifier: "com.example.library", entitlements: entitlements),
        )
        let expected = try VPhoneSigner.sign(
            ldid, options: .init(identifier: "com.example.library", mergesExisting: true, style: .appleAdHoc),
        )
        let directory = try VPhoneSignFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("mixed.dylib")
        try VPhoneSignFatSliceTests.fat(cmsFirst ? [cms, ldid] : [ldid, cms]).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
        try #require(VPhoneSigner.needsAdHocLibraryResign(fileAt: file))
        #expect(try VPhoneSigner.upgradeAdHocLibrary(fileAt: file))
        #expect(!VPhoneSigner.needsAdHocLibraryResign(fileAt: file))
        let upgraded = try Data(contentsOf: file)
        #expect(try VPhoneSigner.entitlements(in: upgraded) == VPhoneSigner.entitlements(in: ldid))
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.int16Value == 0o444)
        #expect(try !VPhoneSigner.upgradeAdHocLibrary(fileAt: file))
        let after = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect(try #require(attrs[.systemFileNumber] as? NSNumber) == #require(after[.systemFileNumber] as? NSNumber))
        #expect(try Data(contentsOf: file) == upgraded)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["mixed.dylib"])
        // Let lipo independently verify the rebuilt architecture table.
        for (arch, image) in [("arm64e", cms), ("arm64", expected)] {
            let extracted = directory.appendingPathComponent(arch)
            let result = try VPhoneSignFixtures.run(
                URL(fileURLWithPath: "/usr/bin/lipo"), [file.path, "-thin", arch, "-output", extracted.path],
            )
            try #require(result.status == 0, "\(result.error)")
            #expect(try Data(contentsOf: extracted) == image, "\(arch) slice")
        }
    }

    @Test(arguments: [false, true])
    func `upgrade keeps non-library and already ad-hoc slices intact`(executable: Bool) throws {
        let directory = try VPhoneSignFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("mixed")
        let dylib = try Data(contentsOf: VPhoneSignFixtures.url("hello-dylib"))
        let ldid = try VPhoneSigner.sign(dylib, options: .init(identifier: "library"))
        var other = try Data(contentsOf: VPhoneSignFixtures.url(executable ? "hello-arm64" : "hello-dylib"))
        other.storeLittleEndian(UInt32(CPU_SUBTYPE_ARM64E), at: 8)
        let preserved = try VPhoneSigner.sign(
            other, options: .init(identifier: "preserved", style: executable ? .ldid : .appleAdHoc),
        )
        let legacy = VPhoneSignFatSliceTests.thin32(CPU_TYPE_ARM64_32)
        let expected = try VPhoneSigner.sign(ldid, options: .init(identifier: "library", style: .appleAdHoc))
        let input = executable ? [legacy, ldid, preserved] : [preserved, ldid, legacy]
        let output = executable ? [legacy, expected, preserved] : [preserved, expected, legacy]
        try VPhoneSignFatSliceTests.fat(input).write(to: file)
        #expect(try VPhoneSigner.upgradeAdHocLibrary(fileAt: file))
        #expect(try Data(contentsOf: file) == VPhoneSignFatSliceTests.fat(output))
    }

    @Test
    func `two library slices keep distinct identifiers when both need upgrading`() throws {
        let directory = try VPhoneSignFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("two-libraries")
        let dylib = try Data(contentsOf: VPhoneSignFixtures.url("hello-dylib"))
        var bundle = dylib
        bundle.storeLittleEndian(UInt32(CPU_SUBTYPE_ARM64E), at: 8)
        bundle.storeLittleEndian(UInt32(MH_BUNDLE), at: 12)
        let inputs = try [dylib, bundle].enumerated().map { index, image in
            try VPhoneSigner.sign(image, options: .init(identifier: "slice-\(index)"))
        }
        try VPhoneSignFatSliceTests.fat(inputs).write(to: file)
        #expect(try VPhoneSigner.upgradeAdHocLibrary(fileAt: file))
        let slices = try VPhoneMachOFile(data: Data(contentsOf: file)).slices
        #expect(try slices.map { try $0.embeddedIdentifier() } == ["slice-0", "slice-1"])
        #expect(!VPhoneSigner.needsAdHocLibraryResign(fileAt: file))
    }

    @Test
    func `a malformed library leaves the source and its directory intact`() throws {
        let directory = try VPhoneSignFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("truncated")
        let data = try Data(contentsOf: VPhoneSignFixtures.url("hello-dylib")).prefix(32)
        try data.write(to: file)
        #expect(throws: VPhoneSignError.self) { try VPhoneSigner.upgradeAdHocLibrary(fileAt: file) }
        #expect(try Data(contentsOf: file) == data)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["truncated"])
    }

    // MARK: - RootHide library ad-hoc upgrade detection

    private struct FakeCMSIdentity: VPhoneSigningIdentity {
        let commonName = "Test Signer"
        let teamIdentifier = "TEAM123456"
        var beforeSigning: @Sendable () throws -> Void = {}
        func cms(codeDirectory _: Data, cdHashes _: [Data]) throws -> Data {
            try beforeSigning()
            return Data(repeating: 0x30, count: 64)
        }
    }

    @Test(arguments: VPhoneSignFatSliceTests.legacyCPUTypes)
    func `needsAdHocLibraryResign looks past a preserved 32-bit-header slice`(cpuType: Int32) throws {
        let dylib = try Data(contentsOf: VPhoneSignFixtures.url("hello-dylib"))
        let ldidDylib = try VPhoneSigner.sign(dylib, options: .init(identifier: "hello-dylib", style: .ldid))
        let legacy = VPhoneSignFatSliceTests.thin32(cpuType)
        #expect(VPhoneSigner.needsAdHocLibraryResign(in: VPhoneSignFatSliceTests.fat([ldidDylib, legacy])))
        #expect(VPhoneSigner.needsAdHocLibraryResign(in: VPhoneSignFatSliceTests.fat([legacy, ldidDylib])))
    }

    @Test
    func `needsAdHocLibraryResign leaves a fat file with an i386 slice alone`() throws {
        let dylib = try Data(contentsOf: VPhoneSignFixtures.url("hello-dylib"))
        let ldidDylib = try VPhoneSigner.sign(dylib, options: .init(identifier: "hello-dylib", style: .ldid))
        let i386 = VPhoneSignFatSliceTests.thin32(CPU_TYPE_X86)
        #expect(!VPhoneSigner.needsAdHocLibraryResign(in: VPhoneSignFatSliceTests.fat([i386, ldidDylib])))
    }

    @Test
    func `needsAdHocLibraryResign flags ldid dylibs and leaves ad-hoc, CMS and executables alone`() throws {
        let dylib = try Data(contentsOf: VPhoneSignFixtures.url("hello-dylib"))
        let executable = try Data(contentsOf: VPhoneSignFixtures.url("hello-arm64"))

        // ldid-signed dylib (flags == 0, no CMS) needs upgrade to CS_ADHOC.
        let ldidDylib = try VPhoneSigner.sign(dylib, options: .init(identifier: "hello-dylib", style: .ldid))
        #expect(VPhoneSigner.needsAdHocLibraryResign(in: ldidDylib))

        // After Apple ad-hoc re-sign, it no longer needs upgrade and passes codesign --verify.
        let adHocDylib = try VPhoneSigner.sign(ldidDylib, options: .init(identifier: "hello-dylib", style: .appleAdHoc))
        #expect(!VPhoneSigner.needsAdHocLibraryResign(in: adHocDylib))

        // Real CMS-signed dylib is left untouched.
        let cmsDylib = try VPhoneSigner.sign(
            dylib,
            options: .init(identifier: "hello-dylib", style: .ldid, identity: FakeCMSIdentity()),
        )
        #expect(!VPhoneSigner.needsAdHocLibraryResign(in: cmsDylib))

        // Executables (MH_EXECUTE) are never flagged so app remap classification stays intact.
        let ldidExecutable = try VPhoneSigner.sign(executable, options: .init(identifier: "hello-arm64", style: .ldid))
        #expect(!VPhoneSigner.needsAdHocLibraryResign(in: ldidExecutable))

        // Non-Mach-O input is ignored.
        #expect(!VPhoneSigner.needsAdHocLibraryResign(in: Data("#!/bin/sh\n".utf8)))

        // Non-zero startIndex Data slices work without rebasing copies.
        let padded = Data(count: 13) + ldidDylib
        #expect(VPhoneSigner.needsAdHocLibraryResign(in: padded[13...]))
        let paddedAdHoc = Data(count: 13) + adHocDylib
        #expect(!VPhoneSigner.needsAdHocLibraryResign(in: paddedAdHoc[13...]))

        // Truncated SuperBlob (< 44 bytes) safely requests upgrade instead of trapping.
        var truncatedSuperBlob = Data()
        for word: UInt32 in [0xFADE_0CC0, 20, 1, 0, 20] {
            var be = word.bigEndian
            withUnsafeBytes(of: &be) { truncatedSuperBlob.append(contentsOf: $0) }
        }
        #expect(VPhoneCodeSignature.needsAdHocUpgrade(in: truncatedSuperBlob))
    }
}
