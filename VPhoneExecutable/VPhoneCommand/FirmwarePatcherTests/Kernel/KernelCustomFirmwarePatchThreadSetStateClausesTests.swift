// KernelCustomFirmwarePatchThreadSetStateClausesTests.swift
//
// thread_set_state_internal as three kernels ship it, from its PACIBSP to just
// past the allow label: cloudOS 27.2 `vresearch101` (24B115) 0x1D2C734..0x1D2C9B0,
// cloudOS 26.4 `vphone600` 0x1D58170..0x1D583E0 and cloudOS 26.3 `vphone600`
// 0xB5D0F8..0xB5D2B0. The fixtures are the
// kernels' own bytes, so the shapes are the shipped ones and not a hand-written
// idea of them.
//
// Absolute addresses do not survive into a fixture, so the builder repoints what
// the matchers read and nothing else: the entitlement-string ADRP/ADD pairs are
// re-encoded onto the string this image carries, and every BL is replaced by a
// NOP so none points outside the image. Each replacement word comes from
// ARM64Encoder.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

@Suite("kernel-exp-frida thread_set_state clauses")
struct KernelCustomFirmwarePatchThreadSetStateClausesTests {
    static let fn27 = Data(base64Encoded: "fyMD1f8DAtH8bwKp+mcDqfhfBKn2VwWp9E8Gqf17B6n9wwGR+wMHqvQDBqr5AwSq9gMDqvcDAqr1AwGq8wMAqsYBADbgAxOq+AMFqsySAJThAwCq4AMbquIDFarjAxeq5AMWqt9KH5TlAxiqYAAANAABgFIYAQAU5R8AuXQASDdocsF5aA/4NoDQONW8kgCU4AsA+eADE6q5kgCU/AMAqg2QAJSYQwyRkItB+fEDGKoRUPDyMBrB2giORfjxAxCq8AMIqtFW6/IwGsHa8QMQqvFHwdofAhHrQAAAVECOONT6AxCqegwANuEDAKpocsF5yAP4NugLQPmfAwjrYAMAVLoACDf6AEg3GAAAFIAAgFLAA1/WiMCAUl8DCGpgAgBU4AMcquEHAPnrjwCUubwTlOEHQPmgAQA0oRj/0CEkM5HgC0D5ONIdlOEHQPngAAA1oRj/0CGwM5HgC0D5MtIdlOEHQPkgDQA0OwIAtGhywXnoAfg2aBdAuZCPQfkwAQC0kWMMkfEj9/IwGsHa8QMQqvFHwdofAhHrQAAAVECOONQJGkC5HwEJa+EAAFQ0Bkg2aHLBeWgD+DfaAAg3GgFINxgAABTaBgg3Ov9XNjcAABSIwIBSXwMIakACAFS/JgBxCAIAVCgAgFIIIdUaSUiAUh8BCWpgAQBUoRj/0CEkM5HgC0D5CNIdlMAAADWhGP/QIbAzkeALQPkD0h2UYAcANOADHKoE0P+XQAIANL8+AHEIAgBUKACAUggh1RoJAphSHwEJamABAFShGP/QISQzkeALQPn00R2UwAAANaEY/9AhsDOR4AtA+e/RHZTgBAA0CACA0prQONVJ00S5")!
    static let fn26 = Data(base64Encoded: "fyMD1f8DAtH8bwKp+mcDqfhfBKn2VwWp9E8Gqf17B6n9wwGR/AMHqvQDBqr5AwWq9gMDqvgDAqr1AwGq8wMAquQPAPlmAEg3aHLBeagQ+DaA0DjVr44AlOALAPngAxOqrI4AlPsDAKraiwCUd0MMkXCLQfnxAxeqEVDw8jAawdoIjkX48QMQqvADCKrRVuvyMBrB2vEDEKrxR8HaHwIR60AAAFRAjjjU+gMQqroNADbhAwCqaHLBeQgD+DboC0D5fwMI66ACAFS6AAg3+gBINxIAABSAAIBSwANf1ojAgFJfAwhqoAEAVOADG6rhBwD5uIsAlP/gEpThB0D54AAANGEX/7Ah5AKR4AtA+cvLHJThB0D5wAsANNwFALRocsF5iAX4NvnTACn5Axiq+AMVqvUDFqqWF0C54AMbqvQDAapHmf+X4QMUqt8CAGv2AxWq9QMYqvgDGar500ApoAMAVHoACDe6AFA3GgAAFIiAgFJfAwhq4AIAVOADAard4BKUgAIANPACQPlwAQC0F1Dw8vEDF6owGsHa8QMQqvFHwdofAhHrQAAAVECOONThAxCqAgAAFAEAgNKDF4C54AGAUuIDFaoEAIDSBQCAUlHy/ZeUBEg2aHLBeWgC+Dd6AAg3ugBINxAAABSIwIBSXwMIaqABAFS/JgBxaAEAVCgAgFIIIdUaSUiAUh8BCWrAAABUYRf/sCHkApHgC0D5h8sclGADADTgAxuqWNH/l6ABADS/PgBxaAEAVCgAgFIIIdUaCQKYUh8BCWrAAABUYRf/sCHkApHgC0D5eMsclIABADQIAIDSmtA41UnLRLlqghCR")!

    static let fn263 = Data(base64Encoded: "fyMD1fxvuqn6ZwGp+F8CqfZXA6n0TwSp/XsFqf1DAZH0Awaq+QMFqvoDBKr1AwOq9wMCqvYDAarzAwCqZgBIN2hywXloC/g2gNA41caOAJT4AwCq4AMTqsOOAJQRQAyREIhB+RFQ8PIwGsHa8QMQqvFHwdofAhHrQAAAVECOONQRYgGREC5A+dFW6/IwGsHa8QMQqvFHwdofAhHrQAAAVECOONRwCAA2aHLBeWgD+DYfABjrIAMAVLAACDfwAEg3FgAAFIAAgFLAA1/WiMCAUh8CCGogAgBU+wMAqvwDEKrCiwCUJ5kSlPADHKroAwCq4AMbqigBADQhp/+QIegakeADGKrF3ByU8AMcqugDAKrgAxuqSAYANNQESDZocsF5yAL4N3AACDewAEg3EwAAFIjAgFIfAghqAAIAVN8mAHHIAQBUKACAUggh1hpJSIBSHwEJaiABAFQhp/+QIegakfsDAKrgAxiqrNwclOgDAKrgAxuqSAMANCTU/5egAQA03z4AcWgBAFQoAIBSCCHWGgkCmFIfAQlqwAAAVCGn/5Ah6BqR4AMYqpzcHJSAAQA0CACA0pjQONU=")!

    static let entitlement = "com.apple.private.thread-set-state"

    /// ADRP offsets of the entitlement-string references, from the function start.
    static let refs27 = [0x138, 0x1F8, 0x248]
    static let refs26 = [0x100, 0x210, 0x24C]
    static let refs263 = [0xF8, 0x158, 0x19C]

    /// Expected record offsets, from the function start.
    static let exception27 = 0xF0
    static let audit27 = 0x168
    static let debug27 = 0x228
    static let exception26 = 0xB8
    static let debug26 = 0x22C
    static let exception263 = 0xAC
    static let debug263 = 0x17C

    static func words(_ data: Data) -> [UInt32] {
        stride(from: 0, to: data.count, by: 4).map { offset in
            data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian }
        }
    }

    static func word(_ image: Data, at offset: Int) -> UInt32 {
        image.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian }
    }

    static func fixture(
        _ function: Data, refs: [Int],
        duplicated: Bool = false, withEntitlementString: Bool = true,
    ) throws -> (patcher: KernelCustomFirmwarePatcher, functionOffset: Int) {
        var block = words(function)
        let secondCopy = block.count + 8
        if duplicated {
            block += [UInt32](repeating: 0xD4D4_D4D4, count: 8)
            block += words(function)
        }
        block += [UInt32](repeating: 0xD4D4_D4D4, count: 8)

        // findString walks back to the preceding NUL, so the string needs one.
        block.append(0)
        let stringWord = block.count
        if withEntitlementString {
            var bytes = Array(entitlement.utf8) + [0]
            while bytes.count.isMultiple(of: 4) == false { bytes.append(0) }
            block += stride(from: 0, to: bytes.count, by: 4).map {
                UInt32(bytes[$0]) | UInt32(bytes[$0 + 1]) << 8 | UInt32(bytes[$0 + 2]) << 16 | UInt32(bytes[$0 + 3]) << 24
            }
        }

        var (image, blockOffset) = KernelAksUnlockBagTests.kernel(withBlock: block)
        let functionOffset = blockOffset
        let stringOffset = blockOffset + stringWord * 4

        for copy in duplicated ? [0, secondCopy * 4] : [0] {
            // Every BL in the body would otherwise point outside the image.
            for offset in stride(from: 0, to: function.count, by: 4) {
                let at = functionOffset + copy + offset
                if word(image, at: at) & 0xFC00_0000 == 0x9400_0000 {
                    image.replaceSubrange(at ..< at + 4, with: ARM64.nop)
                }
            }
            for ref in refs {
                let adrpAt = functionOffset + copy + ref
                let rd = word(image, at: adrpAt) & 0x1F
                let add = word(image, at: adrpAt + 4)
                image.replaceSubrange(adrpAt ..< adrpAt + 4, with: try #require(
                    ARM64Encoder.encodeADRP(rd: rd, pc: UInt64(adrpAt), target: UInt64(stringOffset))))
                image.replaceSubrange(adrpAt + 4 ..< adrpAt + 8, with: try #require(
                    ARM64Encoder.encodeAddImm12(
                        rd: add & 0x1F, rn: (add >> 5) & 0x1F, imm12: UInt32(stringOffset & 0xFFF))))
            }
        }

        let patcher = KernelCustomFirmwarePatcher(data: image, verbose: false)
        patcher.parseMachO()
        patcher.buildADRPIndex()
        patcher.buildBLIndex()
        return (patcher, functionOffset)
    }

    static func records(_ patcher: KernelCustomFirmwarePatcher) -> [String: PatchRecord] {
        Dictionary(uniqueKeysWithValues: patcher.patches.map { ($0.patchID, $0) })
    }

    @Test("cloudOS 27.2: each shape is found once, at the site the kernel has it")
    func found27() throws {
        let (patcher, fn) = try Self.fixture(Self.fn27, refs: Self.refs27)
        patcher.patchThreadSetStateClauses()
        let byID = Self.records(patcher)
        #expect(patcher.patches.count == 3)
        #expect(patcher.patchesNotNeeded.isEmpty)
        #expect(byID["kernel-exp-frida_tss_clause_exception"]?.fileOffset == fn + Self.exception27)
        #expect(byID["kernel-exp-frida_tss_clause_audit"]?.fileOffset == fn + Self.audit27)
        #expect(byID["kernel-exp-frida_tss_clause_debug_flavors"]?.fileOffset == fn + Self.debug27)
        for record in patcher.patches {
            #expect(record.afterDisasm.hasPrefix("b "))
        }
    }

    /// 26.4 reports a wrong audit token and goes on; 26.3 does not look at it.
    @Test("Before cloudOS 26.6 no call is refused for its audit token", arguments: [
        (fn26, refs26, exception26, debug26, "refuses none"), (fn263, refs263, exception263, debug263, "does not look"),
    ] as [(Data, [Int], Int, Int, String)])
    func auditTokenNotRefused(function: Data, refs: [Int], exception: Int, debug: Int, fact: String) throws {
        let (patcher, fn) = try Self.fixture(function, refs: refs)
        patcher.patchThreadSetStateClauses()
        let byID = Self.records(patcher)
        #expect(patcher.patches.count == 2)
        #expect(byID["kernel-exp-frida_tss_clause_exception"]?.fileOffset == fn + exception)
        #expect(byID["kernel-exp-frida_tss_clause_debug_flavors"]?.fileOffset == fn + debug)
        #expect(Array(patcher.patchesNotNeeded.keys) == ["kernel-exp-frida_tss_clause_audit"])
        #expect(patcher.patchesNotNeeded.values.first?.contains(fact) == true)
    }

    @Test("Two copies of the function write nothing")
    func ambiguous() throws {
        let (patcher, _) = try Self.fixture(
            Self.fn27, refs: Self.refs27, duplicated: true)
        patcher.patchThreadSetStateClauses()
        #expect(patcher.patches.isEmpty)
    }

    @Test("Without the entitlement string nothing is written")
    func noAnchor() throws {
        let (patcher, _) = try Self.fixture(
            Self.fn27, refs: Self.refs27, withEntitlementString: false)
        patcher.patchThreadSetStateClauses()
        #expect(patcher.patches.isEmpty)
    }
}
