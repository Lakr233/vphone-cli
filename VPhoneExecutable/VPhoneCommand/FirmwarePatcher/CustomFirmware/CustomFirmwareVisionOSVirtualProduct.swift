// CustomFirmwareVisionOSVirtualProduct.swift — The product visionOS shows on a plain display.
//
// wakeboardd picks its display by the product type MobileGestalt answers. The
// research kernel's device tree names the generic virtual product, which
// wakeboardd does not know, so it finds no display at all. MobileGestalt also
// lists virtual products of the headset, and wakeboardd shows those on an
// ordinary framebuffer. Which ones is read from both, so a release that adds or
// drops a product is answered by its own files.

import Foundation
import VPhonePatchKit

public enum CustomFirmwareVisionOSVirtualProduct {
    public enum Finding: Equatable, Sendable {
        /// The `/product/product-id` to present.
        case product(Data)
        /// wakeboardd takes the product the guest has already.
        case notNeeded(String)
    }

    /// One record of MobileGestalt's product table.
    struct Product: Equatable {
        /// `/product/product-id`, a SHA-1 of the product's name.
        let identifier: Data
        let isVirtual: Bool
        let type: UInt32
    }

    static let mobileGestalt = "/usr/lib/libMobileGestalt.dylib"
    static let productTypeSymbol = "_MGGetProductType"
    /// The product every research virtual machine's device tree presents.
    static let virtualMachineProductID = Data(base64Encoded: "UT13EFwE1E/xcpFIvIZC6UYOjpc=")!
    /// The headset's virtual product that Home was seen on. It is taken only
    /// when the guest's own files name it, and settles between several.
    public static let knownProductID = Data(base64Encoded: "Z/7NpsIWJyzM76tqwMpW0t8Ep6E=")!

    public static func find(wakeboardd: Data, in chunks: DyldSharedCacheChunkSet) throws -> Finding {
        try choose(from: products(in: constants(of: mobileGestalt, in: chunks)), displays: displayedTypes(in: wakeboardd))
    }

    static func choose(from products: [Product], displays: Set<UInt32>) throws -> Finding {
        guard let current = products.first(where: { $0.identifier == virtualMachineProductID }) else {
            throw PatcherError.patchSiteNotFound("MobileGestalt's product table has no virtual machine")
        }
        if displays.contains(current.type) {
            return .notNeeded("wakeboardd has a display for the virtual machine's own product")
        }
        let candidates = products.filter { $0.isVirtual && displays.contains($0.type) }
        if let known = candidates.first(where: { $0.identifier == knownProductID }) { return .product(known.identifier) }
        guard candidates.count == 1, let only = candidates.first else {
            throw PatcherError.patchSiteNotFound("wakeboardd has a display for \(candidates.count) virtual products, expected one")
        }
        return .product(only.identifier)
    }

    // MARK: - MobileGestalt's products

    /// The records around the virtual machine's own, which is in the table once.
    static func products(in constants: Data) throws -> [Product] {
        let constants = Data(constants)
        guard let own = constants.range(of: virtualMachineProductID),
              constants.range(of: virtualMachineProductID, in: own.upperBound..<constants.endIndex) == nil
        else { throw PatcherError.patchSiteNotFound("MobileGestalt does not name the virtual machine's product once") }

        func product(at offset: Int) -> Product? {
            guard offset >= 0, offset <= constants.count - 32 else { return nil }
            let identifier = constants.subdata(in: offset..<offset + 20)
            let flags = constants.loadLE(UInt32.self, at: offset + 20)
            let type = constants.loadLE(UInt32.self, at: offset + 24)
            guard flags <= 1, type != 0, constants.loadLE(UInt32.self, at: offset + 28) == 0,
                  identifier.contains(where: { $0 != 0 }) else { return nil }
            return Product(identifier: identifier, isVirtual: flags == 1, type: type)
        }
        guard let current = product(at: own.lowerBound), current.isVirtual else {
            throw PatcherError.patchSiteNotFound("MobileGestalt's product table has another layout")
        }
        var products = [current]
        var offset = own.lowerBound - 32
        while let next = product(at: offset) { products.append(next); offset -= 32 }
        offset = own.lowerBound + 32
        while let next = product(at: offset) { products.append(next); offset += 32 }
        guard products.count > 1, Set(products.map(\.identifier)).count == products.count else {
            throw PatcherError.patchSiteNotFound("MobileGestalt's product table has another layout")
        }
        return products
    }

    private static func constants(of image: String, in chunks: DyldSharedCacheChunkSet) throws -> Data {
        let address = try DyldSharedCacheSymbolResolver(chunks: chunks).headerAddress(ofImage: image)
        let prefix = try chunks.readAtVMA(address, length: 32)
        let commands = Int(prefix.loadLE(UInt32.self, at: 20))
        guard prefix.loadLE(UInt32.self, at: 0) == 0xFEED_FACF, commands <= 1 << 20 else {
            throw PatcherError.invalidFormat("MobileGestalt Mach-O header")
        }
        let header = try chunks.readAtVMA(address, length: 32 + commands)
        guard let section = MachOParser.parseSections(from: header)["__TEXT,__const"],
              section.size > 0, section.size <= 1 << 24
        else { throw PatcherError.invalidFormat("MobileGestalt constants") }
        return try chunks.readAtVMA(section.address, length: Int(section.size))
    }

    // MARK: - wakeboardd's displays

    /// The product types wakeboardd compares MobileGestalt's answer with for
    /// equality, each of which selects one of its displays.
    static func displayedTypes(in data: Data) throws -> Set<UInt32> {
        guard let symbols = MachOSymbolTargets(data: data),
              let text = MachOParser.parseSections(from: data)["__TEXT,__text"], text.address % 4 == 0,
              text.size <= UInt64(data.count), UInt64(text.fileOffset) <= UInt64(data.count) - text.size
        else { throw PatcherError.invalidFormat("wakeboardd text section") }
        let base = Int(text.fileOffset)
        let code = ARM64Disassembler().disassemble(data.subdata(in: base..<base + Int(text.size)), at: text.address)

        var names: [UInt64: String?] = [:]
        func calledSymbol(_ instruction: ARM64Instruction) -> String? {
            guard instruction.mnemonic == "bl", let target = CustomFirmwareVisionOSFramePacing.immediate(instruction),
                  target >= 0 else { return nil }
            if let known = names[UInt64(target)] { return known }
            let name = symbols.importName(atStub: UInt64(target))
            names[UInt64(target)] = name
            return name
        }
        let switches = code.indices.filter { calledSymbol(code[$0]) == productTypeSymbol }
            .map { comparedTypes(in: code[($0 + 1)...].prefix(64)) }
            .filter { !$0.isEmpty }
        guard switches.count == 1, let types = switches.first else {
            throw PatcherError.patchSiteNotFound("wakeboardd chooses its display by product type in \(switches.count) places, expected one")
        }
        return types
    }

    /// Constants that decide a `b.eq` or `b.ne` on x0, up to the next call. A
    /// binary search also compares with constants that are no product; those
    /// decide an ordered branch.
    private static func comparedTypes(in code: ArraySlice<ARM64Instruction>) -> Set<UInt32> {
        var values: [String: UInt64] = [:]
        var types: Set<UInt32> = []
        // `w8` and `x8` are one register.
        func number(_ register: ARM64Register) -> String { String(register.description.dropFirst()) }
        for (index, instruction) in zip(code.indices, code) {
            guard let operands = instruction.detail?.operands else { break }
            switch instruction.mnemonic {
            case "bl", "blr", "blraa", "blrab", "ret", "retab", "retaa":
                return types
            case "mov" where operands.count == 2 && operands[1].type == .immediate:
                let value = UInt64(bitPattern: operands[1].imm)
                values[number(operands[0].reg)] = operands[0].reg.description.hasPrefix("w") ? value & 0xFFFF_FFFF : value
            case "movk" where operands.count == 2 && operands[1].type == .immediate && operands[1].shift.amount < 64:
                let register = number(operands[0].reg), shift = UInt64(operands[1].shift.amount)
                guard let value = values[register], shift <= 48 else { continue }
                values[register] = value & ~(0xFFFF << shift) | (UInt64(bitPattern: operands[1].imm) & 0xFFFF) << shift
            case "cmp" where operands.count == 2 && operands[1].type == .register && number(operands[0].reg) == "0":
                guard index + 1 < code.endIndex, ["b.eq", "b.ne"].contains(code[index + 1].mnemonic),
                      let value = values[number(operands[1].reg)], let type = UInt32(exactly: value), type != 0
                else { continue }
                types.insert(type)
            case "cmp", "cmn", "tst", "cbz", "cbnz", "tbz", "tbnz":
                continue
            default:
                // Anything else that writes a register makes it unknown.
                guard let first = operands.first, first.type == .register, !instruction.mnemonic.hasPrefix("st") else { continue }
                if number(first.reg) == "0" { return types }
                values[number(first.reg)] = nil
            }
        }
        return types
    }
}
