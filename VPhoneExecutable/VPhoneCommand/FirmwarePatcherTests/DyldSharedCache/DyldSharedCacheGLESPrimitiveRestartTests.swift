@testable import FirmwarePatcher
import Darwin
import Foundation
import Testing
import VPhonePatchKit

@_silgen_name("sys_icache_invalidate")
private func invalidateGLESRestartTestCode(_ memory: UnsafeMutableRawPointer, _ count: Int)

@Suite("GLES primitive restart fallback")
struct DyldSharedCacheGLESPrimitiveRestartTests {
    typealias Patcher = DyldSharedCacheGLESPrimitiveRestartPatcher
    let entry: UInt64 = 0x2000

    // Original 23G90 renderer instructions, frozen as input evidence. Patch
    // replacements themselves are produced exclusively by ARM64Encoder.
    func entryFixture() -> Data {
        let words: [UInt32] = [
            0xd503237f, 0xd10303ff, 0xa9066ffc, 0xa90767fa,
            0xa9085ff8, 0xa90957f6, 0xa90a4ff4, 0xa90b7bfd,
            0x9102c3fd, 0xf940c408, 0xb4000748, 0xaa0003f3,
            0x9140041a, 0x394f6f49, 0x37003529, 0xaa0703f4,
            0xaa0603f8, 0xaa0503f9, 0xaa0403f5, 0xaa0303f7,
            0xaa0203f6, 0x3945e269, 0x721c093f, 0x54000060,
        ]
        return words.reduce(into: Data()) { $0 += ARM64.encodeU32($1) }
    }

    func stateFixture() -> Data {
        let words: [UInt32] = [
            0xf9403408, 0x52878a89, 0x38696908, 0x7100011f,
            0x1a9f07e8, 0x52827b89, 0x38296808, 0xb949a808,
            0x32110108, 0xb909a808, 0xd65f03c0,
        ]
        return words.reduce(into: Data()) { $0 += ARM64.encodeU32($1) }
    }

    func decode(_ data: Data) -> [ARM64Instruction] { ARM64Disassembler().disassemble(data, at: entry) }

    @Test func `recovers split address calculations and rejects changed state flow`() throws {
        // Frozen 24A94425 updater: ADD + byte access replaced indexed accesses.
        let words: [UInt32] = [
            0xf9403408, 0x52878a89, 0x8b090108, 0x39400108, 0x7100011f,
            0x1a9f07e8, 0x52827b89, 0x8b090009, 0x39000128, 0xb949a808,
            0x32110108, 0xb909a808, 0xd65f03c0,
        ]
        let original = words.reduce(into: Data()) { $0 += ARM64.encodeU32($1) }
        #expect(try Patcher.stateFields(in: decode(original)) == .init(pointerOffset: 0x68, enabledOffset: 0x3c54))
        for count in 0 ..< 9 {
            #expect(throws: PatcherError.self) { try Patcher.stateFields(in: decode(Data(original.prefix(count * 4)))) }
        }
        for index in [0, 1, 2, 3, 4, 5, 6, 7, 8] {
            var changed = original
            changed.replaceSubrange(index * 4 ..< index * 4 + 4, with: ARM64.nop)
            #expect(throws: PatcherError.self) { try Patcher.stateFields(in: decode(changed)) }
        }
        var wrongState = original
        wrongState.replaceSubrange(3 * 4 ..< 4 * 4, with: try #require(ARM64Encoder.encodeLdrBUnsignedOffset(rt: 8, rn: 0, offset: 0)))
        #expect(throws: PatcherError.self) { try Patcher.stateFields(in: decode(wrongState)) }
    }

    @Test func `recovers actual fields and rejects stale layouts`() throws {
        let fields = try Patcher.stateFields(in: decode(stateFixture()))
        #expect(fields == .init(pointerOffset: 0x68, enabledOffset: 0x3c54))
        let site = try Patcher.findEntry(in: decode(entryFixture()))
        #expect(site.address == entry)
        #expect(site.existingCave == nil)

        var relocated = stateFixture()
        relocated.replaceSubrange(0 ..< 4, with: try #require(ARM64Encoder.encodeLdrXUnsignedOffset(rt: 8, rn: 0, offset: 0x38)))
        relocated.replaceSubrange(4 ..< 8, with: try #require(ARM64Encoder.encodeMovzW(rd: 9, imm16: 0x2568)))
        #expect(try Patcher.stateFields(in: decode(relocated)) == .init(pointerOffset: 0x38, enabledOffset: 0x2568))
        var wrongBase = stateFixture()
        wrongBase.replaceSubrange(0 ..< 4, with: try #require(ARM64Encoder.encodeLdrXUnsignedOffset(rt: 8, rn: 1, offset: 0x68)))
        #expect(throws: (any Error).self) { try Patcher.stateFields(in: decode(wrongBase)) }
        var cachedInstead = stateFixture()
        cachedInstead.replaceSubrange(8 ..< 12, with: try #require(ARM64Encoder.encodeLdrBUnsignedOffset(rt: 8, rn: 0, offset: 0)))
        #expect(throws: (any Error).self) { try Patcher.stateFields(in: decode(cachedInstead)) }
        var wrongEntry = entryFixture()
        wrongEntry.replaceSubrange(0 ..< 4, with: ARM64.ret)
        #expect(throws: (any Error).self) { try Patcher.findEntry(in: decode(wrongEntry)) }
        wrongEntry = entryFixture()
        wrongEntry.replaceSubrange(20 * 4 ..< 21 * 4, with: ARM64.nop)
        #expect(throws: (any Error).self) { try Patcher.findEntry(in: decode(wrongEntry)) }
    }

    /// The installer probes the cache before it lowers arm64e.x1 instructions,
    /// so the probe has to know both forms. Only the lowered one may be moved
    /// into a trampoline.
    @Test(arguments: [0xDAC1_A7FE, 0xDAC1_87FE] as [UInt32]) // pacibsppc, pacnbibsppc
    func `an entry that signs with its address is found and moved only once lowered`(word: UInt32) throws {
        var original = entryFixture()
        original.replaceSubrange(0 ..< 4, with: ARM64.encodeU32(word))
        let probed = try Patcher.findEntry(in: decode(original))
        #expect(probed.address == entry)
        #expect(probed.existingCave == nil)
        #expect(throws: PatcherError.self) { try Patcher.requireMovableEntry(probed, lowersFirst: false) }
        try Patcher.requireMovableEntry(probed, lowersFirst: true)

        let signing = try #require(decode(original).first)
        original.replaceSubrange(0 ..< 4, with: try #require(try VPhoneArm64eX1Lowering.replacement(for: signing)))
        let lowered = try Patcher.findEntry(in: decode(original))
        #expect(original == entryFixture())
        try Patcher.requireMovableEntry(lowered, lowersFirst: false)

        // The rest of the entry is checked as before.
        original.replaceSubrange(0 ..< 4, with: ARM64.encodeU32(word))
        original.replaceSubrange(4 ..< 8, with: ARM64.nop)
        #expect(throws: PatcherError.self) { try Patcher.findEntry(in: decode(original)) }
    }

    /// A dry run that accepts what the write refuses turns a missed patch into
    /// a failed one, and an update stops at a failed one.
    @Test func `a dry run refuses what the write would refuse`() throws {
        let signing = ARM64.encodeU32(0xDAC1_A7FE) // pacibsppc
        func cache(entry: Data) -> SyntheticDyldCache {
            .init(images: [.init(installName: Patcher.imagePath, functions: [
                (Patcher.symbolName, entry), (Patcher.stateSymbol, stateFixture()),
            ], hasTextSegment: true)])
        }
        func patch(_ directory: URL, dryRun: Bool, lowersFirst: Bool) throws -> DyldSharedCacheGLESPrimitiveRestartPatch {
            try Patcher.patch(chunksDirectory: directory, dryRun: dryRun, lowersFirst: lowersFirst, log: nil)
        }
        func refusal(_ directory: URL, dryRun: Bool, lowersFirst: Bool) -> String? {
            do {
                _ = try patch(directory, dryRun: dryRun, lowersFirst: lowersFirst)
                return nil
            } catch PatcherError.patchSiteNotFound(let reason) {
                return reason
            } catch {
                Issue.record(error)
                return nil
            }
        }
        try cache(entry: signing + entryFixture().dropFirst(4)).withDirectory { directory in
            // Nothing lowers the cache: on a Mac that runs arm64e.x1 itself, or
            // with that patch off.
            let probe = refusal(directory, dryRun: true, lowersFirst: false)
            #expect(probe?.contains("signs with its own address") == true)
            #expect(probe?.contains("lower") == false)
            let beforeLowering = try patch(directory, dryRun: true, lowersFirst: true)
            #expect(beforeLowering.sitesWritten == 0)
            // The write looks at the instruction itself, whatever was expected.
            #expect(refusal(directory, dryRun: false, lowersFirst: true) == probe)
        }
        try cache(entry: entryFixture()).withDirectory { directory in
            let probe = try patch(directory, dryRun: true, lowersFirst: false)
            #expect(probe.sitesWritten == 0)
            let first = try patch(directory, dryRun: false, lowersFirst: false)
            #expect(first.sitesWritten == 2)
            let second = try patch(directory, dryRun: false, lowersFirst: false)
            #expect(second.wasAlreadyPatched)
        }
    }

    @Test func `admits only unused padding or its complete previous trampoline`() throws {
        let fields = try Patcher.stateFields(in: decode(stateFixture()))
        let site = try Patcher.findEntry(in: decode(entryFixture()))
        let padding: Range<UInt64> = 0x1000 ..< 0x1100
        var bytes = Data(repeating: 0, count: padding.count)
        bytes[0] = 1
        func read(_ at: UInt64, _ count: Int) -> Data {
            Data(bytes[Int(at - padding.lowerBound) ..< Int(at - padding.lowerBound) + count])
        }
        let plan = try Patcher.plan(site: site, fields: fields, padding: padding, read: read)
        #expect(plan.cave == 0x1004)
        #expect(plan.program.count == 68)
        #expect(!plan.alreadyPatched)
        bytes.replaceSubrange(4 ..< 4 + plan.program.count, with: plan.program)
        var patchedEntry = entryFixture()
        patchedEntry.replaceSubrange(0 ..< 4, with: plan.branch)
        let previous = try Patcher.findEntry(in: decode(patchedEntry))
        let again = try Patcher.plan(site: previous, fields: fields, padding: padding, read: read)
        #expect(again.alreadyPatched)
        #expect(again.program == plan.program)
        bytes[4] ^= 1
        #expect(throws: (any Error).self) { try Patcher.plan(site: previous, fields: fields, padding: padding, read: read) }
        #expect(throws: (any Error).self) {
            try Patcher.plan(site: .init(address: entry, existingCave: 0x4000), fields: fields, padding: padding, read: read)
        }
        #expect(throws: (any Error).self) {
            try Patcher.plan(site: site, fields: fields, padding: padding) { _, count in Data(repeating: 0xFF, count: count) }
        }
    }

    #if arch(arm64)
    @Test func `executes disabled indexed strip selection and authenticates both returns`() throws {
        // The original continuation returns 1; the new early fallback returns
        // 0. Execute real generated instructions for all primitive/flag/state
        // combinations, including noncanonical nonzero GLboolean values.
        let fields = Patcher.StateFields(pointerOffset: 0x18, enabledOffset: 0x2f)
        var code = try #require(ARM64Encoder.encodeB(from: 0, to: 0x100)) + ARM64.movW0_1 + ARM64.retab
        code += Data(repeating: 0, count: 0x100 - code.count)
        code += try Patcher.trampoline(at: 0x100, returningTo: 4, fields: fields)
        let memory = try #require(mmap(nil, 0x4000, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0))
        try #require(memory != MAP_FAILED)
        defer { munmap(memory, 0x4000) }
        code.copyBytes(to: memory.assumingMemoryBound(to: UInt8.self), count: code.count)
        try #require(mprotect(memory, 0x4000, PROT_READ | PROT_EXEC) == 0)
        invalidateGLESRestartTestCode(memory, code.count)
        typealias Function = @convention(c) (UnsafeMutableRawPointer, UInt32, UInt32) -> UInt32
        let run = unsafeBitCast(memory, to: Function.self)
        let context = UnsafeMutableRawPointer.allocate(byteCount: 64, alignment: 8)
        let state = UnsafeMutableRawPointer.allocate(byteCount: 64, alignment: 8)
        defer { context.deallocate(); state.deallocate() }
        context.initializeMemory(as: UInt8.self, repeating: 0, count: 64)
        state.initializeMemory(as: UInt8.self, repeating: 0, count: 64)
        context.storeBytes(of: state, toByteOffset: Int(fields.pointerOffset), as: UnsafeMutableRawPointer.self)
        for enabled: UInt8 in [0, 1, 2, 255] {
            state.storeBytes(of: enabled, toByteOffset: Int(fields.enabledOffset), as: UInt8.self)
            for flags: UInt32 in [0, 1, 2, 3, 4, .max] {
                for mode: UInt32 in Array(0 ... 6) + [.max] {
                    let fallback = enabled == 0 && [1, 3].contains(flags) && [3, 5].contains(mode)
                    #expect(run(context, flags, mode) == (fallback ? 0 : 1))
                }
            }
        }
    }
    #endif
}
