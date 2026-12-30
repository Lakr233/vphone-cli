// KDKBaseVTableSymbols.swift — Recover unexported kernel C++ base-class virtual
// method symbols from `com.apple.kernel`'s vtables for out-of-tree extra kexts.
//
// A stripped kernelcache's `symbols.json.gz` names every symbol referenced by
// Apple's own kexts plus the kernel's base vtables (`__ZTV11OSMetaClass`,
// `__ZTV15OSMetaClassBase`, `__ZTV8OSObject`, `__ZTV15IORegistryEntry`,
// `__ZTV9IOService`, `__ZTV12IOUserClient`). An extra kext (such as VMAppleKRW)
// subclassing `IOService` / `IOUserClient` may reference inherited KPI virtual
// methods that no shipped kext referenced directly and that therefore never
// entered `com.apple.kernel`'s synthesized `LC_SYMTAB`.
//
// On arm64e, every virtual method slot in a kernel vtable is a
// `DYLD_CHAINED_PTR_64_KERNEL_CACHE` authenticated IA pointer (`addrDiv == 1`)
// signed with the 16-bit PAC discriminator `ptrauth_string_discriminator` of
// the method's original base-class declaration. Walking the owning class's
// vtable and matching the exact 16-bit discriminator (read from the extra
// kext's own `LC_DYLD_CHAINED_FIXUPS` auth-bind entry, or computed via
// SipHash-2-4) locates the target implementation in `com.apple.kernel`'s
// `__TEXT_EXEC` with zero hardcoded offsets.
//
// The same slots also correct names the map has at a wrong address. BinDiff gave
// many small virtual methods (`IORegistryEntry::attachToParent`,
// `IOService::getResources`, ...) the address of a similar function. A shipped
// kext is linked again by address and never notices, but an extra kext binds by
// name, and its vtables would call the wrong functions.
//
// Only invoked when `extraKexts` is non-empty, leaving default mixes byte-identical.

import Foundation
import VPhonePatchKit

enum KDKBaseVTableSymbols {
    /// Part of the cache key of every mix with an extra kext: raise it when the
    /// names an extra kext is linked against change.
    static let revision = 2

    /// Known Libkern / IOKit base-class inheritance chains (most-derived -> root),
    /// used as a fallback when an undefined symbol has no auth-bind entry in the
    /// extra kext's chained fixups.
    static let classAncestors: [String: [String]] = [
        "OSMetaClassBase": ["OSMetaClassBase"],
        "OSMetaClass": ["OSMetaClass", "OSMetaClassBase"],
        "OSObject": ["OSObject", "OSMetaClassBase"],
        "IORegistryEntry": ["IORegistryEntry", "OSObject", "OSMetaClassBase"],
        "IOService": ["IOService", "IORegistryEntry", "OSObject", "OSMetaClassBase"],
        "IOUserClient": ["IOUserClient", "IOService", "IORegistryEntry", "OSObject", "OSMetaClassBase"],
    ]

    /// Compute clang's 16-bit `ptrauth_string_discriminator(string)`:
    /// `(llvm::getPointerAuthStableSipHash(string) % 0xFFFF) + 1`.
    static func ptrauthStringDiscriminator(_ string: String) -> UInt16 {
        KernelFunctionPointerType(encoding: string).discriminator
    }

    /// Compute the 16-bit arm64e C++ vtable PAC discriminator for a Mach-O
    /// mangled symbol name (stripping the single Mach-O leading `_`).
    static func vtableDiscriminator(forMachOSymbol symbol: String) -> UInt16 {
        let itanium = symbol.hasPrefix("_") ? String(symbol.dropFirst()) : symbol
        return ptrauthStringDiscriminator(itanium)
    }

    /// Parsed leading class name and suffix of a Mach-O Itanium nested member symbol,
    /// e.g. `"__ZNK11OSMetaClass6retainEv"` -> `isConst: true`, `className: "OSMetaClass"`,
    /// `memberSuffix: "6retainEv"`, `vtableSymbol: "__ZTV11OSMetaClass"`.
    struct ParsedMemberSymbol: Equatable {
        let isConst: Bool
        let className: String
        let memberSuffix: String

        var vtableSymbol: String {
            "__ZTV\(className.count)\(className)"
        }

        func mangled(forClass name: String) -> String {
            let prefix = isConst ? "_ZNK" : "_ZN"
            return "\(prefix)\(name.count)\(name)\(memberSuffix)"
        }
    }

    /// Parse a Mach-O Itanium member function symbol (`__ZN...` or `__ZNK...`).
    static func parseMemberSymbol(_ symbol: String) -> ParsedMemberSymbol? {
        var rest: Substring
        let isConst: Bool
        if symbol.hasPrefix("__ZNK") {
            isConst = true
            rest = symbol.dropFirst(5)
        } else if symbol.hasPrefix("__ZN") {
            isConst = false
            rest = symbol.dropFirst(4)
        } else {
            return nil
        }

        // Read decimal length prefix of the class name.
        var length = 0
        var digits = 0
        while let ch = rest.first, let digit = ch.wholeNumberValue, ch.isASCII {
            length = length * 10 + digit
            digits += 1
            rest = rest.dropFirst()
            if length > 256 { return nil }
        }
        guard digits > 0, length > 0, rest.count > length else { return nil }
        let className = String(rest.prefix(length))
        let memberSuffix = String(rest.dropFirst(length))
        guard !memberSuffix.isEmpty else { return nil }
        return ParsedMemberSymbol(isConst: isConst, className: className, memberSuffix: memberSuffix)
    }

    /// Candidate discriminators for `parsed`, ordered from most-specific to base-most
    /// (covering methods declared on a base class and overridden on a derived class).
    static func candidateDiscriminators(for parsed: ParsedMemberSymbol) -> [UInt16] {
        let classes = classAncestors[parsed.className] ?? [parsed.className]
        var seen = Set<UInt16>()
        var result: [UInt16] = []
        for cls in classes {
            let disc = ptrauthStringDiscriminator(parsed.mangled(forClass: cls))
            if seen.insert(disc).inserted {
                result.append(disc)
            }
        }
        return result
    }

    /// One decoded vtable slot inside `com.apple.kernel`.
    struct VTableSlot: Equatable {
        let slotAddress: UInt64
        let target: UInt64
        let diversity: UInt16
    }

    /// Walk `com.apple.kernel`'s vtable starting at `vtableAddress` (`+16` onwards)
    /// and decode all contiguous `DYLD_CHAINED_PTR_64_KERNEL_CACHE` authenticated IA
    /// (`addrDiv == 1`, `key == 0`, `cacheLevel == 0`) pointers targeting kernel code.
    static func readVTableSlots(
        at vtableAddress: UInt64,
        in collection: KDKKernelCollection,
        kernel: KDKImage,
        vtableAddresses: Set<UInt64>,
    ) throws -> [VTableSlot] {
        let codeSegments = kernel.segments.filter {
            $0.name == "__TEXT_EXEC" || $0.name == "__TEXT_BOOT_EXEC"
        }
        guard let dataSegment = kernel.segments.first(where: { $0.contains(vtableAddress) }) else {
            return []
        }
        let endAddress = dataSegment.address &+ dataSegment.memorySize
        var slots: [VTableSlot] = []
        var cursor = vtableAddress &+ 16
        while cursor + 8 <= endAddress {
            // Stop at the next vtable. Other names do not end this one: the map has
            // placeholders for addresses inside a vtable.
            if vtableAddresses.contains(cursor) {
                break
            }
            let offset = try Int(collection.offset(of: cursor))
            let raw = try collection.bytes.u64(offset)
            // DYLD_CHAINED_PTR_64_KERNEL_CACHE:
            // target:30 cacheLevel:2 diversity:16 addrDiv:1 key:2 next:12 isAuth:1
            let isAuth = (raw >> 63) & 1 == 1
            let key = (raw >> 49) & 3
            let addrDiv = (raw >> 48) & 1 == 1
            let cacheLevel = (raw >> 30) & 3
            guard isAuth, key == 0, addrDiv, cacheLevel == 0 else {
                break
            }
            let target = collection.baseAddress &+ (raw & 0x3FFF_FFFF)
            guard codeSegments.contains(where: { $0.contains(target) }) else {
                break
            }
            let diversity = UInt16((raw >> 32) & 0xFFFF)
            slots.append(VTableSlot(slotAddress: cursor, target: target, diversity: diversity))
            cursor &+= 8
        }
        return slots
    }

    /// Undefined symbols imported by a standalone 64-bit Mach-O kext, along with
    /// any exact 16-bit IA `addrDiv == 1` auth-bind discriminator recorded in its
    /// `LC_DYLD_CHAINED_FIXUPS`.
    static func importedSymbols(in kextMachO: Data) throws -> (undefined: Set<String>, authBindDiversity: [String: UInt16]) {
        let bytes = KDKMachO.Bytes(data: kextMachO.startIndex == 0 ? kextMachO : Data(kextMachO))
        let (_, commands) = try KDKMachO.loadCommands(in: bytes, at: 0)

        var undefined = Set<String>()
        if let symtab = commands.first(where: { $0.command == KDKMachO.lcSymtab }) {
            for sym in try KDKMachO.symbols(symtab.bytes, in: bytes) where sym.isUndefined && !sym.name.isEmpty {
                undefined.insert(sym.name)
            }
        }

        var authBindDiversity: [String: UInt16] = [:]
        if let fixups = commands.first(where: { $0.command == KDKMachO.lcDyldChainedFixups }) {
            let segments = commands.compactMap(\.segment)
            let parsed = try parseChainedAuthBinds(fixupsCommand: fixups.bytes, segments: segments, in: bytes)
            for (name, div) in parsed {
                undefined.insert(name)
                if authBindDiversity[name] == nil {
                    authBindDiversity[name] = div
                }
            }
        }

        return (undefined, authBindDiversity)
    }

    /// Parse `LC_DYLD_CHAINED_FIXUPS` of a standalone kext Mach-O and extract
    /// `(symbolName, diversity)` for every `auth-bind` entry (`key == IA`, `addrDiv == 1`).
    private static func parseChainedAuthBinds(
        fixupsCommand: [UInt8],
        segments: [KDKMachO.Segment],
        in bytes: KDKMachO.Bytes,
    ) throws -> [(String, UInt16)] {
        let dataOff = Int(fixupsCommand.le(UInt32.self, 8))
        let dataSize = Int(fixupsCommand.le(UInt32.self, 12))
        guard dataSize >= 28 else { return [] }
        try bytes.check(dataOff, dataSize)

        let startsOffset = try Int(bytes.u32(dataOff + 4))
        let importsOffset = try Int(bytes.u32(dataOff + 8))
        let symbolsOffset = try Int(bytes.u32(dataOff + 12))
        let importsCount = try Int(bytes.u32(dataOff + 16))
        let importsFormat = try bytes.u32(dataOff + 20)

        guard importsFormat == 1 || importsFormat == 2 || importsFormat == 3 else { return [] }
        let entrySize = importsFormat == 1 ? 4 : (importsFormat == 2 ? 8 : 16)
        var importNames: [String] = []
        importNames.reserveCapacity(importsCount)
        let symTableStart = dataOff + symbolsOffset
        let symTableEnd = dataOff + dataSize
        for idx in 0 ..< importsCount {
            let entryPos = dataOff + importsOffset + idx * entrySize
            let nameOff: Int
            if importsFormat == 1 {
                let word = try bytes.u32(entryPos)
                nameOff = Int(word >> 9)
            } else if importsFormat == 2 {
                let word = try bytes.u32(entryPos)
                nameOff = Int(word >> 9)
            } else {
                let word = try bytes.u64(entryPos)
                nameOff = Int((word >> 17) & 0xFFFF_FFFF)
            }
            let strStart = symTableStart + nameOff
            guard strStart >= symTableStart, strStart < symTableEnd else {
                importNames.append("")
                continue
            }
            var end = strStart
            while end < symTableEnd, (try? bytes.u8(end)) != 0 {
                end += 1
            }
            let raw = try bytes.bytes(strStart, end - strStart)
            importNames.append(String(decoding: raw, as: UTF8.self))
        }

        let startsInImage = dataOff + startsOffset
        let segCount = try Int(bytes.u32(startsInImage))
        var result: [(String, UInt16)] = []

        for segIndex in 0 ..< segCount {
            let segInfoOff = try Int(bytes.u32(startsInImage + 4 + segIndex * 4))
            guard segInfoOff != 0 else { continue }
            let segInfo = startsInImage + segInfoOff
            let pageSize = try Int(bytes.u16(segInfo + 4))
            let pointerFormat = try bytes.u16(segInfo + 6)
            let segmentOffset = try Int(bytes.u64(segInfo + 8))
            let pageCount = try Int(bytes.u16(segInfo + 20))

            // Formats with arm64e auth-bind:
            //   1  = DYLD_CHAINED_PTR_ARM64E (stride 8, ordinal 16)
            //   6  = DYLD_CHAINED_PTR_ARM64E_USERLAND (stride 8, ordinal 16)
            //   7  = DYLD_CHAINED_PTR_ARM64E_KERNEL (stride 4, ordinal 16)
            //   12 = DYLD_CHAINED_PTR_ARM64E_USERLAND24 (stride 8, ordinal 24)
            let stride: Int
            let ordinalMask: UInt64
            switch pointerFormat {
            case 1, 6:
                stride = 8
                ordinalMask = 0xFFFF
            case 7:
                stride = 4
                ordinalMask = 0xFFFF
            case 12:
                stride = 8
                ordinalMask = 0xFF_FFFF
            default:
                continue
            }

            // Locate segment's file offset (usually matches segmentOffset from Mach-O header).
            let fileBase: Int
            if segIndex < segments.count {
                fileBase = Int(segments[segIndex].fileOffset)
            } else {
                fileBase = segmentOffset
            }

            for pageIdx in 0 ..< pageCount {
                let pageStart = try bytes.u16(segInfo + 22 + pageIdx * 2)
                if pageStart == 0xFFFF { continue }
                var offset = fileBase + pageIdx * pageSize + Int(pageStart)
                var steps = 0
                while offset + 8 <= bytes.count, steps < 65536 {
                    steps += 1
                    let raw = try bytes.u64(offset)
                    let isAuth = (raw >> 63) & 1 == 1
                    let isBind = (raw >> 62) & 1 == 1
                    let next = Int((raw >> 51) & 0x7FF)
                    if isAuth && isBind {
                        let key = (raw >> 49) & 3
                        let addrDiv = (raw >> 48) & 1 == 1
                        if key == 0 && addrDiv {
                            let diversity = UInt16((raw >> 32) & 0xFFFF)
                            let ordinal = Int(raw & ordinalMask)
                            if ordinal < importNames.count, !importNames[ordinal].isEmpty {
                                result.append((importNames[ordinal], diversity))
                            }
                        }
                    }
                    if next == 0 { break }
                    offset += next * stride
                }
            }
        }
        return result
    }

    /// Augment `known` (`address -> [symbolName]`) with missing KPI C++ virtual
    /// method symbols imported by `extraKextMachOs`, resolved by matching 16-bit
    /// arm64e PAC vtable discriminators inside `com.apple.kernel`'s vtables, and
    /// move a virtual method `known` has elsewhere to where the vtable says.
    ///
    /// A name is moved only on the discriminator the extra kext's own vtable
    /// signs it with; all other entries stay as they are.
    static func augmentKnown(
        _ known: [UInt64: [String]],
        in collection: KDKKernelCollection,
        extraKextMachOs: [Data],
    ) throws -> (known: [UInt64: [String]], added: [(name: String, address: UInt64)]) {
        guard !extraKextMachOs.isEmpty else { return (known, []) }
        let kernel = try collection.image(KDKKernelCollection.kernelIdentifier)

        // Collect all KPI-exported symbol names from __LINKINFO,__symbolsets.
        var kpiSymbols = Set<String>()
        if let section = kernel.sections.first(where: { $0.segmentName == "__LINKINFO" && $0.name == "__symbolsets" }) {
            let plist = try collection.plist(at: section.address, count: section.size)
            for set in plist["SymbolsSets"] as? [[String: Any]] ?? [] {
                for sym in set["Symbols"] as? [[String: Any]] ?? [] {
                    let name = sym["SymbolName"] as? String ?? ""
                    let alias = sym["AliasTarget"] as? String ?? ""
                    if !name.isEmpty, alias.isEmpty {
                        kpiSymbols.insert(name)
                    }
                }
            }
        }

        // Index already-known names and vtables. A name at several addresses is
        // defined at the lowest one (`synthesizeSymbols`).
        var knownByName: [String: Set<UInt64>] = [:]
        var vtableAddresses = Set<UInt64>()
        for (address, names) in known {
            for name in names where !name.isEmpty {
                knownByName[name, default: []].insert(address)
                if name.hasPrefix("__ZTV") {
                    vtableAddresses.insert(address)
                }
            }
        }

        // Gather all undefined symbols (and exact auth-bind discriminators) from extra kexts.
        var symbols = Set<String>()
        var exactDiversities: [String: UInt16] = [:]
        for machO in extraKextMachOs {
            let imported = try importedSymbols(in: machO)
            // A GOT entry is signed with 0, a vtable slot never is.
            for (sym, div) in imported.authBindDiversity where div != 0 && exactDiversities[sym] == nil {
                exactDiversities[sym] = div
            }
            for sym in imported.undefined where kpiSymbols.contains(sym) && (knownByName[sym] == nil || exactDiversities[sym] != nil) {
                symbols.insert(sym)
            }
        }
        guard !symbols.isEmpty else { return (known, []) }

        // Cache decoded vtable slots by vtable symbol name.
        var vtableCache: [String: [VTableSlot]] = [:]
        func slots(forVTable vtableName: String) throws -> [VTableSlot] {
            if let cached = vtableCache[vtableName] { return cached }
            guard let vtableAddr = knownByName[vtableName]?.min() else {
                vtableCache[vtableName] = []
                return []
            }
            let decoded = try readVTableSlots(
                at: vtableAddr,
                in: collection,
                kernel: kernel,
                vtableAddresses: vtableAddresses,
            )
            vtableCache[vtableName] = decoded
            return decoded
        }

        var updated = known
        var added: [(name: String, address: UInt64)] = []

        for symbol in symbols.sorted() {
            guard let parsed = parseMemberSymbol(symbol) else { continue }
            let vtableName = parsed.vtableSymbol
            let tableSlots = try slots(forVTable: vtableName)
            guard !tableSlots.isEmpty else { continue }

            let candidates: [UInt16] = if let exact = exactDiversities[symbol] {
                [exact]
            } else {
                candidateDiscriminators(for: parsed)
            }

            var matchedTargets = Set<UInt64>()
            for disc in candidates {
                let hits = tableSlots.filter { $0.diversity == disc }
                if !hits.isEmpty {
                    matchedTargets = Set(hits.map(\.target))
                    break
                }
            }

            guard !matchedTargets.isEmpty else { continue }
            let current = knownByName[symbol] ?? []
            // Two slots with one discriminator: the map's own answer stands if
            // it is one of them.
            if let address = current.min(), matchedTargets.contains(address) { continue }
            guard matchedTargets.count == 1, let target = matchedTargets.first else {
                throw PatcherError.invalidFormat(
                    "ambiguous vtable PAC discriminator for \(symbol) in \(vtableName): matched \(matchedTargets.count) distinct targets",
                )
            }

            for address in current where address != target {
                updated[address]?.removeAll { $0 == symbol }
                if updated[address]?.isEmpty == true {
                    updated[address] = nil
                }
            }
            if !(updated[target]?.contains(symbol) ?? false) {
                updated[target, default: []].append(symbol)
            }
            added.append((name: symbol, address: target))
        }

        return (updated, added)
    }
}
