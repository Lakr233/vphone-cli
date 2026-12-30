@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

@Suite("KDK base vtable symbol recovery")
struct KDKBaseVTableSymbolsTests {
    static let kcBase: UInt64 = 0xFFFF_FE00_0700_0000

    @Test("SipHash-2-4 ptrauth_string_discriminator matches clang arm64e values")
    func discriminatorMatchesClang() {
        // Values verified directly against `xcrun clang -arch arm64e`
        // `__builtin_ptrauth_string_discriminator(...)` and clang++ `-S` vtable output.
        #expect(KDKBaseVTableSymbols.ptrauthStringDiscriminator("_ZN9IOService6PMinitEv") == 0xE8DE)
        #expect(KDKBaseVTableSymbols.ptrauthStringDiscriminator("_ZN15OSMetaClassBase8DispatchE5IORPC") == 0x9209)
        #expect(KDKBaseVTableSymbols.ptrauthStringDiscriminator("_ZNK15OSMetaClassBase6retainEv") == 0x2E4A)
        #expect(KDKBaseVTableSymbols.ptrauthStringDiscriminator("_ZNK15OSMetaClassBase7releaseEv") == 0x3A87)
        #expect(KDKBaseVTableSymbols.ptrauthStringDiscriminator("_ZNK15OSMetaClassBase7releaseEi") == 0xBAA2)
        #expect(KDKBaseVTableSymbols.ptrauthStringDiscriminator("_ZN12IOUserClient24registerNotificationPortEP8ipc_portjj") == 0xBCEF)
        #expect(KDKBaseVTableSymbols.vtableDiscriminator(forMachOSymbol: "__ZN9IOService6PMinitEv") == 0xE8DE)
    }

    @Test("parses Mach-O Itanium member symbols and computes vtable names and ancestor discriminators")
    func parsesMemberSymbols() throws {
        let pmInit = try #require(KDKBaseVTableSymbols.parseMemberSymbol("__ZN9IOService6PMinitEv"))
        #expect(!pmInit.isConst)
        #expect(pmInit.className == "IOService")
        #expect(pmInit.memberSuffix == "6PMinitEv")
        #expect(pmInit.vtableSymbol == "__ZTV9IOService")

        let metaRetain = try #require(KDKBaseVTableSymbols.parseMemberSymbol("__ZNK11OSMetaClass6retainEv"))
        #expect(metaRetain.isConst)
        #expect(metaRetain.className == "OSMetaClass")
        #expect(metaRetain.memberSuffix == "6retainEv")
        #expect(metaRetain.vtableSymbol == "__ZTV11OSMetaClass")
        // Ancestor candidates include OSMetaClassBase::retain (0x2E4A), which is the
        // discriminator clang actually signs OSMetaClass::retain with in __ZTV11OSMetaClass.
        #expect(KDKBaseVTableSymbols.candidateDiscriminators(for: metaRetain).contains(0x2E4A))

        #expect(KDKBaseVTableSymbols.parseMemberSymbol("_IOLog") == nil)
        #expect(KDKBaseVTableSymbols.parseMemberSymbol("__ZTV9IOService") == nil)
    }

    /// Encode a `DYLD_CHAINED_PTR_64_KERNEL_CACHE` authenticated IA `addrDiv == 1` slot.
    private static func authKernelPointer(targetOffset: UInt64, diversity: UInt16) -> UInt64 {
        (1 << 63) // isAuth = 1
            | (0 << 49) // key = IA
            | (1 << 48) // addrDiv = 1
            | (UInt64(diversity) << 32)
            | (targetOffset & 0x3FFF_FFFF)
    }

    /// Build a minimal synthetic `MH_FILESET` kernel collection with `com.apple.kernel`
    /// containing `__DATA_CONST` vtables, `__TEXT_EXEC` code, and `__LINKINFO,__symbolsets`.
    private static func syntheticKernelCollection(
        vtableSlots: [(offset: Int, raw: UInt64)],
        kpiSymbols: [String],
    ) throws -> Data {
        let symbolSetsPlist: [String: Any] = [
            "SymbolsSets": [
                [
                    "CFBundleIdentifier": "com.apple.kpi.iokit",
                    "Symbols": kpiSymbols.map { ["SymbolName": $0] },
                ],
            ],
        ]
        let plistBytes = [UInt8](try PropertyListSerialization.data(fromPropertyList: symbolSetsPlist, format: .xml, options: 0))

        func section(_ seg: String, _ name: String, _ off: UInt64, _ size: UInt64) -> KDKMachO.Section {
            .init(
                name: name, segmentName: seg, address: kcBase + off, size: size, offset: UInt32(off),
                align: 3, relocationOffset: 0, relocationCount: 0, flags: 0, reserved1: 0, reserved2: 0, reserved3: 0,
            )
        }

        func segment(_ name: String, _ off: UInt64, _ size: UInt64, _ sections: [KDKMachO.Section] = []) -> [UInt8] {
            var out: [UInt8] = []
            KDKMachO.write(
                .init(
                    command: KDKMachO.lcSegment64, commandSize: UInt32(72 + 80 * sections.count),
                    name: name, address: kcBase + off, memorySize: size, fileOffset: off, fileSize: size,
                    maxProtection: 5, initialProtection: 5, sectionCount: UInt32(sections.count), flags: 0, sections: sections,
                ),
                to: &out,
            )
            return out
        }

        func header(_ type: UInt32, _ loads: [[UInt8]]) -> [UInt8] {
            let flat = loads.flatMap(\.self)
            return KDKMachO.Header(
                magic: KDKMachO.magic64, cpuType: 0x0100_000C, cpuSubtype: 2, fileType: type,
                commandCount: UInt32(loads.count), commandsSize: UInt32(flat.count),
                flags: type == KDKMachO.mhFileset ? 0 : KDKMachO.mhDylibInCache, reserved: 0,
            ).bytes + flat
        }

        var entry: [UInt8] = []
        let nameBytes = Array((KDKKernelCollection.kernelIdentifier + "\0").utf8)
        let entrySize = ((32 + nameBytes.count) + 7) & ~7
        entry.appendLE(KDKMachO.lcFilesetEntry)
        entry.appendLE(UInt32(entrySize))
        entry.appendLE(kcBase + 0x1000)
        entry.appendLE(UInt64(0x1000))
        entry.appendLE(UInt32(32))
        entry.appendLE(UInt32(0))
        entry += nameBytes
        entry += [UInt8](repeating: 0, count: entrySize - entry.count)

        var bytes = [UInt8](repeating: 0, count: 0x8000)
        let top = header(KDKMachO.mhFileset, [
            segment("__TEXT", 0, 0x2000),
            segment("__TEXT_EXEC", 0x2000, 0x2000),
            segment("__DATA_CONST", 0x4000, 0x2000),
            segment("__LINKINFO", 0x6000, 0x2000),
            entry,
        ])
        bytes.replaceSubrange(0 ..< top.count, with: top)

        let kernel = header(0x2, [
            segment("__TEXT", 0x1000, 0x1000),
            segment("__TEXT_EXEC", 0x2000, 0x2000, [section("__TEXT_EXEC", "__text", 0x2000, 0x2000)]),
            segment("__DATA_CONST", 0x4000, 0x2000, [section("__DATA_CONST", "__const", 0x4000, 0x2000)]),
            segment("__LINKINFO", 0x6000, 0x2000, [section("__LINKINFO", "__symbolsets", 0x6000, UInt64(plistBytes.count))]),
        ])
        bytes.replaceSubrange(0x1000 ..< 0x1000 + kernel.count, with: kernel)
        bytes.replaceSubrange(0x6000 ..< 0x6000 + plistBytes.count, with: plistBytes)

        for (offset, raw) in vtableSlots {
            bytes.setLE(raw, at: offset)
        }
        return Data(bytes)
    }

    /// Build a minimal synthetic kext Mach-O whose `LC_SYMTAB` declares `undefinedSymbols`.
    /// `vtableBinds` are vtable slots bound to one of them, by its index, with the
    /// discriminator the slot is signed with.
    private static func syntheticKextMachO(undefinedSymbols: [String], vtableBinds: [(Int, UInt16)] = []) -> Data {
        var strings: [UInt8] = [0]
        var nlist: [UInt8] = []
        for sym in undefinedSymbols {
            let strx = UInt32(strings.count)
            strings += Array(sym.utf8) + [0]
            nlist.appendLE(strx)
            nlist.append(KDKSymbol.typeExternal) // N_UNDF | N_EXT
            nlist.append(0)
            nlist.appendLE(UInt16(0))
            nlist.appendLE(UInt64(0))
        }
        let symOff = 0x100
        let strOff = symOff + nlist.count

        var symtab: [UInt8] = []
        symtab.appendLE(KDKMachO.lcSymtab)
        symtab.appendLE(UInt32(24))
        symtab.appendLE(UInt32(symOff))
        symtab.appendLE(UInt32(undefinedSymbols.count))
        symtab.appendLE(UInt32(strOff))
        symtab.appendLE(UInt32(strings.count))

        var loads = symtab, commandCount: UInt32 = 1
        var tail: [UInt8] = []
        if !vtableBinds.isEmpty {
            // One segment with the slots, then the chained fixups that bind them.
            let slotsOff = (strOff + strings.count + 7) & ~7
            for (index, bind) in vtableBinds.enumerated() {
                let next: UInt64 = index + 1 < vtableBinds.count ? 2 : 0
                tail.appendLE(UInt64(bind.0) | UInt64(bind.1) << 32 | 1 << 48 | next << 51 | 3 << 62)
            }
            let fixupsOff = slotsOff + tail.count
            var fixups: [UInt8] = []
            let startsOff = 28, importsOff = startsOff + 8 + 24
            for word in [0, startsOff, importsOff, importsOff + 4 * undefinedSymbols.count, undefinedSymbols.count, 1, 0, 1, 8] {
                fixups.appendLE(UInt32(word))
            }
            fixups.appendLE(UInt32(24))
            fixups.appendLE(UInt16(0x4000))
            fixups.appendLE(UInt16(7))
            fixups.appendLE(UInt64(slotsOff))
            fixups.appendLE(UInt32(0))
            fixups.appendLE(UInt16(1))
            fixups.appendLE(UInt16(0))
            var nameOffset = 1
            for sym in undefinedSymbols {
                fixups.appendLE(UInt32(nameOffset) << 9)
                nameOffset += sym.utf8.count + 1
            }
            fixups += strings
            KDKMachO.write(
                .init(
                    command: KDKMachO.lcSegment64, commandSize: 72, name: "__DATA_CONST", address: UInt64(slotsOff),
                    memorySize: UInt64(tail.count), fileOffset: UInt64(slotsOff), fileSize: UInt64(tail.count),
                    maxProtection: 3, initialProtection: 3, sectionCount: 0, flags: 0, sections: [],
                ),
                to: &loads,
            )
            for word in [KDKMachO.lcDyldChainedFixups, 16, UInt32(fixupsOff), UInt32(fixups.count)] {
                loads.appendLE(word)
            }
            commandCount = 3
            tail = [UInt8](repeating: 0, count: slotsOff - strOff - strings.count) + tail + fixups
        }

        let hdr = KDKMachO.Header(
            magic: KDKMachO.magic64, cpuType: 0x0100_000C, cpuSubtype: 2, fileType: 0xB,
            commandCount: commandCount, commandsSize: UInt32(loads.count), flags: 0, reserved: 0,
        ).bytes + loads

        var bytes = [UInt8](repeating: 0, count: strOff + strings.count) + tail
        bytes.replaceSubrange(0 ..< hdr.count, with: hdr)
        bytes.replaceSubrange(symOff ..< symOff + nlist.count, with: nlist)
        bytes.replaceSubrange(strOff ..< strOff + strings.count, with: strings)
        return Data(bytes)
    }

    @Test("resolves missing base-class virtual methods from kernel vtables via PAC discriminators")
    func resolvesMissingVTableSymbols() throws {
        let pmInit = "__ZN9IOService6PMinitEv"
        let metaRetain = "__ZNK11OSMetaClass6retainEv"
        let alreadyKnown = "__ZN9IOService5startEPS_"

        let pmInitTarget: UInt64 = 0x2100
        let metaRetainTarget: UInt64 = 0x2240
        let startTarget: UInt64 = 0x2300

        // __ZTV9IOService at 0x4000 (+16: start, +24: PMinit with a wrong name in the map, +32: 0 terminator)
        // __ZTV11OSMetaClass at 0x4100 (+16: retain signed with OSMetaClassBase::retain 0x2E4A)
        let kc = try Self.syntheticKernelCollection(
            vtableSlots: [
                (0x4010, Self.authKernelPointer(targetOffset: startTarget, diversity: KDKBaseVTableSymbols.vtableDiscriminator(forMachOSymbol: alreadyKnown))),
                (0x4018, Self.authKernelPointer(targetOffset: pmInitTarget, diversity: 0xE8DE)),
                (0x4110, Self.authKernelPointer(targetOffset: metaRetainTarget, diversity: 0x2E4A)),
            ],
            kpiSymbols: [pmInit, metaRetain, alreadyKnown],
        )

        let collection = try KDKKernelCollection(kc)
        let initialKnown: [UInt64: [String]] = [
            Self.kcBase + 0x4000: ["__ZTV9IOService"],
            Self.kcBase + 0x4018: ["__ZTV12IOUserServer"],
            Self.kcBase + 0x4100: ["__ZTV11OSMetaClass"],
            Self.kcBase + startTarget: [alreadyKnown],
        ]
        let kext = Self.syntheticKextMachO(undefinedSymbols: [pmInit, metaRetain, alreadyKnown])

        let (augmented, added) = try KDKBaseVTableSymbols.augmentKnown(
            initialKnown,
            in: collection,
            extraKextMachOs: [kext],
        )

        #expect(added.count == 2)
        #expect(augmented[Self.kcBase + pmInitTarget] == [pmInit])
        #expect(augmented[Self.kcBase + metaRetainTarget] == [metaRetain])
        // Pre-existing known entries stay untouched.
        #expect(augmented[Self.kcBase + startTarget] == [alreadyKnown])
    }

    @Test("a virtual method the map has at another function moves to where the vtable has it")
    func correctsWrongNames() throws {
        let attach = "__ZN15IORegistryEntry14attachToParentEPS_PK15IORegistryPlane"
        let start = "__ZN9IOService5startEPS_"
        let attachDiversity = KDKBaseVTableSymbols.vtableDiscriminator(forMachOSymbol: attach)
        let collection = try KDKKernelCollection(Self.syntheticKernelCollection(
            vtableSlots: [
                (0x4010, Self.authKernelPointer(targetOffset: 0x2300, diversity: 0x1111)),
                (0x4018, Self.authKernelPointer(targetOffset: 0x2100, diversity: attachDiversity)),
            ],
            kpiSymbols: [attach, start],
        ))
        let known: [UInt64: [String]] = [
            Self.kcBase + 0x4000: ["__ZTV15IORegistryEntry"],
            // A placeholder inside the vtable does not end it.
            Self.kcBase + 0x4018: ["_kc.com.apple.kernel.DATA_CONST.const.d18"],
            Self.kcBase + 0x2200: [attach],
            Self.kcBase + 0x2240: ["_other", attach],
            Self.kcBase + 0x2300: [start],
        ]
        let kext = Self.syntheticKextMachO(undefinedSymbols: [attach, start], vtableBinds: [(0, attachDiversity)])

        let (augmented, moved) = try KDKBaseVTableSymbols.augmentKnown(known, in: collection, extraKextMachOs: [kext])
        #expect(moved.map(\.name) == [attach])
        #expect(augmented[Self.kcBase + 0x2100] == [attach])
        #expect(augmented[Self.kcBase + 0x2200] == nil)
        #expect(augmented[Self.kcBase + 0x2240] == ["_other"])
        #expect(augmented[Self.kcBase + 0x2300] == [start])

        // Without the kext's own slot for it, a name the map has is left alone.
        let caller = Self.syntheticKextMachO(undefinedSymbols: [attach, start])
        let (same, none) = try KDKBaseVTableSymbols.augmentKnown(known, in: collection, extraKextMachOs: [caller])
        #expect(none.isEmpty)
        #expect(same == known)
    }

    @Test("throws on ambiguous duplicate discriminator targeting two distinct implementations in one vtable")
    func throwsOnAmbiguousCollision() throws {
        let pmInit = "__ZN9IOService6PMinitEv"
        let kc = try Self.syntheticKernelCollection(
            vtableSlots: [
                (0x4010, Self.authKernelPointer(targetOffset: 0x2100, diversity: 0xE8DE)),
                (0x4018, Self.authKernelPointer(targetOffset: 0x2140, diversity: 0xE8DE)),
            ],
            kpiSymbols: [pmInit],
        )
        let collection = try KDKKernelCollection(kc)
        let initialKnown: [UInt64: [String]] = [Self.kcBase + 0x4000: ["__ZTV9IOService"]]
        let kext = Self.syntheticKextMachO(undefinedSymbols: [pmInit])

        #expect(throws: PatcherError.self) {
            _ = try KDKBaseVTableSymbols.augmentKnown(initialKnown, in: collection, extraKextMachOs: [kext])
        }
    }
}
