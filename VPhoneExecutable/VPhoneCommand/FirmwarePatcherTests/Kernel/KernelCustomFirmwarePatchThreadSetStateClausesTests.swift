// KernelCustomFirmwarePatchThreadSetStateClausesTests.swift
//
// thread_set_state_internal as the two kernels ship it, from its PACIBSP to just
// past the allow label: cloudOS 27.2 `vresearch101` (24B115) 0x1D2C734..0x1D2C9B0
// and cloudOS 26.4 `vphone600` 0x1D58170..0x1D583E0. The fixtures are the
// kernels' own bytes, so the shapes are the shipped ones and not a hand-written
// idea of them.
//
// Absolute addresses do not survive into a fixture, so the builder repoints what
// the matchers read and nothing else: the entitlement-string ADRP/ADD pairs are
// re-encoded onto the string this image carries, every BL is replaced by a NOP,
// and the one call the MACF matcher looks for is pointed at a stand-in walk.
// Each replacement word comes from ARM64Encoder.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

@Suite("kernel-exp-frida thread_set_state clauses")
struct KernelCustomFirmwarePatchThreadSetStateClausesTests {
    static let fn27 = Data(base64Encoded: "fyMD1f8DAtH8bwKp+mcDqfhfBKn2VwWp9E8Gqf17B6n9wwGR+wMHqvQDBqr5AwSq9gMDqvcDAqr1AwGq8wMAqsYBADbgAxOq+AMFqsySAJThAwCq4AMbquIDFarjAxeq5AMWqt9KH5TlAxiqYAAANAABgFIYAQAU5R8AuXQASDdocsF5aA/4NoDQONW8kgCU4AsA+eADE6q5kgCU/AMAqg2QAJSYQwyRkItB+fEDGKoRUPDyMBrB2giORfjxAxCq8AMIqtFW6/IwGsHa8QMQqvFHwdofAhHrQAAAVECOONT6AxCqegwANuEDAKpocsF5yAP4NugLQPmfAwjrYAMAVLoACDf6AEg3GAAAFIAAgFLAA1/WiMCAUl8DCGpgAgBU4AMcquEHAPnrjwCUubwTlOEHQPmgAQA0oRj/0CEkM5HgC0D5ONIdlOEHQPngAAA1oRj/0CGwM5HgC0D5MtIdlOEHQPkgDQA0OwIAtGhywXnoAfg2aBdAuZCPQfkwAQC0kWMMkfEj9/IwGsHa8QMQqvFHwdofAhHrQAAAVECOONQJGkC5HwEJa+EAAFQ0Bkg2aHLBeWgD+DfaAAg3GgFINxgAABTaBgg3Ov9XNjcAABSIwIBSXwMIakACAFS/JgBxCAIAVCgAgFIIIdUaSUiAUh8BCWpgAQBUoRj/0CEkM5HgC0D5CNIdlMAAADWhGP/QIbAzkeALQPkD0h2UYAcANOADHKoE0P+XQAIANL8+AHEIAgBUKACAUggh1RoJAphSHwEJamABAFShGP/QISQzkeALQPn00R2UwAAANaEY/9AhsDOR4AtA+e/RHZTgBAA0CACA0prQONVJ00S5")!
    static let fn26 = Data(base64Encoded: "fyMD1f8DAtH8bwKp+mcDqfhfBKn2VwWp9E8Gqf17B6n9wwGR/AMHqvQDBqr5AwWq9gMDqvgDAqr1AwGq8wMAquQPAPlmAEg3aHLBeagQ+DaA0DjVr44AlOALAPngAxOqrI4AlPsDAKraiwCUd0MMkXCLQfnxAxeqEVDw8jAawdoIjkX48QMQqvADCKrRVuvyMBrB2vEDEKrxR8HaHwIR60AAAFRAjjjU+gMQqroNADbhAwCqaHLBeQgD+DboC0D5fwMI66ACAFS6AAg3+gBINxIAABSAAIBSwANf1ojAgFJfAwhqoAEAVOADG6rhBwD5uIsAlP/gEpThB0D54AAANGEX/7Ah5AKR4AtA+cvLHJThB0D5wAsANNwFALRocsF5iAX4NvnTACn5Axiq+AMVqvUDFqqWF0C54AMbqvQDAapHmf+X4QMUqt8CAGv2AxWq9QMYqvgDGar500ApoAMAVHoACDe6AFA3GgAAFIiAgFJfAwhq4AIAVOADAard4BKUgAIANPACQPlwAQC0F1Dw8vEDF6owGsHa8QMQqvFHwdofAhHrQAAAVECOONThAxCqAgAAFAEAgNKDF4C54AGAUuIDFaoEAIDSBQCAUlHy/ZeUBEg2aHLBeWgC+Dd6AAg3ugBINxAAABSIwIBSXwMIaqABAFS/JgBxaAEAVCgAgFIIIdUaSUiAUh8BCWrAAABUYRf/sCHkApHgC0D5h8sclGADADTgAxuqWNH/l6ABADS/PgBxaAEAVCgAgFIIIdUaCQKYUh8BCWrAAABUYRf/sCHkApHgC0D5eMsclIABADQIAIDSmtA41UnLRLlqghCR")!

    static let entitlement = "com.apple.private.thread-set-state"

    /// ADRP offsets of the entitlement-string references, from the function start.
    static let refs27 = [0x138, 0x1F8, 0x248]
    static let refs26 = [0x100, 0x210, 0x24C]
    /// The call to the MACF policy walk, from the function start. 26.4 has none.
    static let macfCall27 = 0x64

    /// Expected record offsets, from the function start.
    static let ignore27 = 0x6C
    static let exception27 = 0xF0
    static let audit27 = 0x168
    static let debug27 = 0x228
    static let exception26 = 0xB8
    static let audit26 = 0x118
    static let debug26 = 0x22C

    /// A stand-in for the policy walk: the three instructions the matcher reads.
    static let walkStub: [UInt32] = [0xD503_237F, 0xF940_114A, 0xF940_BD4A, 0xB400_004A, 0xD65F_03C0]
    /// A callee that is not a policy walk.
    static let plainStub: [UInt32] = [0xD503_237F, 0xD65F_03C0]

    enum Callee { case walk, plain, none }

    static func words(_ data: Data) -> [UInt32] {
        stride(from: 0, to: data.count, by: 4).map { offset in
            data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian }
        }
    }

    static func word(_ image: Data, at offset: Int) -> UInt32 {
        image.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian }
    }

    static func fixture(
        _ function: Data, refs: [Int], callSite: Int?, callee: Callee,
        duplicated: Bool = false, withEntitlementString: Bool = true,
    ) throws -> (patcher: KernelCustomFirmwarePatcher, functionOffset: Int) {
        var block = words(function)
        let secondCopy = block.count + 8
        if duplicated {
            block += [UInt32](repeating: 0xD4D4_D4D4, count: 8)
            block += words(function)
        }
        block += [UInt32](repeating: 0xD4D4_D4D4, count: 8)

        let stubWord = block.count
        switch callee {
        case .walk: block += walkStub
        case .plain: block += plainStub
        case .none: break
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
        let stubOffset = blockOffset + stubWord * 4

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
            if let callSite, callee != .none {
                let at = functionOffset + copy + callSite
                image.replaceSubrange(at ..< at + 4, with: try #require(
                    ARM64Encoder.encodeBL(from: at, to: stubOffset)))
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
        let (patcher, fn) = try Self.fixture(Self.fn27, refs: Self.refs27, callSite: Self.macfCall27, callee: .walk)
        patcher.patchThreadSetStateClauses()
        let byID = Self.records(patcher)
        #expect(patcher.patches.count == 4)
        #expect(byID["kernel-exp-frida_macf_set_state_ignore"]?.fileOffset == fn + Self.ignore27)
        #expect(byID["kernel-exp-frida_tss_clause_exception"]?.fileOffset == fn + Self.exception27)
        #expect(byID["kernel-exp-frida_tss_clause_audit"]?.fileOffset == fn + Self.audit27)
        #expect(byID["kernel-exp-frida_tss_clause_debug_flavors"]?.fileOffset == fn + Self.debug27)
        for record in patcher.patches {
            #expect(record.afterDisasm.hasPrefix("b "))
        }
    }

    @Test("cloudOS 26.4: the three clauses are found, the MACF gate is not there")
    func found26() throws {
        let (patcher, fn) = try Self.fixture(Self.fn26, refs: Self.refs26, callSite: nil, callee: .none)
        patcher.patchThreadSetStateClauses()
        let byID = Self.records(patcher)
        #expect(patcher.patches.count == 3)
        #expect(byID["kernel-exp-frida_macf_set_state_ignore"] == nil)
        #expect(byID["kernel-exp-frida_tss_clause_exception"]?.fileOffset == fn + Self.exception26)
        #expect(byID["kernel-exp-frida_tss_clause_audit"]?.fileOffset == fn + Self.audit26)
        #expect(byID["kernel-exp-frida_tss_clause_debug_flavors"]?.fileOffset == fn + Self.debug26)
    }

    @Test("A call that is not a policy walk leaves the MACF gate alone")
    func calleeIsNotAWalk() throws {
        let (patcher, _) = try Self.fixture(Self.fn27, refs: Self.refs27, callSite: Self.macfCall27, callee: .plain)
        patcher.patchThreadSetStateClauses()
        #expect(Self.records(patcher)["kernel-exp-frida_macf_set_state_ignore"] == nil)
        #expect(patcher.patches.count == 3)
    }

    @Test("Two copies of the function write nothing")
    func ambiguous() throws {
        let (patcher, _) = try Self.fixture(
            Self.fn27, refs: Self.refs27, callSite: Self.macfCall27, callee: .walk, duplicated: true)
        patcher.patchThreadSetStateClauses()
        #expect(patcher.patches.isEmpty)
    }

    @Test("Without the entitlement string nothing is written")
    func noAnchor() throws {
        let (patcher, _) = try Self.fixture(
            Self.fn27, refs: Self.refs27, callSite: Self.macfCall27, callee: .walk, withEntitlementString: false)
        patcher.patchThreadSetStateClauses()
        #expect(patcher.patches.isEmpty)
    }
}
