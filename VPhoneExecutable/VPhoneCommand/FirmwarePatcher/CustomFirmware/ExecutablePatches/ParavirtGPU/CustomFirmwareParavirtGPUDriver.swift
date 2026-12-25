// CustomFirmwareParavirtGPUDriver.swift — which gaps the installed GPU driver has.
//
// The OpenGL ES and indexed-draw repairs make up for what the paravirtual GPU
// driver leaves out when it serialises Metal for the host. Whether a guest needs
// them therefore depends on the driver that is installed, not on the release it
// came from. This reads the driver's own Objective-C methods and gives one of
// three answers for each repair:
//
//   - the gap is there: the repair is needed;
//   - the driver closes it, with the fact that shows it: the repair is not needed;
//   - neither can be shown: a miss, reported with the reason.
//
// Methods come from the relative method lists, their ends from
// LC_FUNCTION_STARTS, and the messages a method sends from the branches to its
// `__objc_stubs`. No address, build number or release is involved.

import Foundation
import VPhonePatchKit

public struct CustomFirmwareParavirtGPUDriver {
    struct Method {
        /// VM address of the first instruction.
        let address: UInt64
        let instructions: [ARM64Instruction]
        /// The selectors the method sends through `__objc_stubs`.
        let sends: Set<String>
    }

    private let data: Data
    private let text: MachOSectionInfo
    private let functionStarts: [UInt64]
    /// VM address of an `__objc_stubs` entry → the selector it sends.
    private let stubs: [UInt64: String]
    private let implementations: [String: Set<UInt64>]
    /// Every selector the driver references, sent through a stub or not.
    let referencedSelectors: Set<String>

    // MARK: - Reading

    public init(data input: Data) throws {
        let data = input.startIndex == 0 ? input : Data(input)
        let sections = MachOParser.parseSections(from: data)
        guard let text = sections["__TEXT,__text"] else {
            throw PatcherError.invalidFormat("not a 64-bit Mach-O with a __TEXT,__text section")
        }
        let references = sections.values.filter { $0.sectionName == "__objc_selrefs" }
        guard let names = sections["__TEXT,__objc_methname"], let methods = sections["__TEXT,__objc_methlist"],
              let stubSection = sections["__TEXT,__objc_stubs"], references.count == 1, let slots = references.first
        else { throw Self.missing("no Objective-C methods, selector references or message stubs") }
        for section in [text, names, methods, stubSection, slots] {
            guard section.size > 0, section.size <= UInt64(data.count),
                  UInt64(section.fileOffset) <= UInt64(data.count) - section.size,
                  section.address <= UInt64(Int64.max) - section.size
            else { throw Self.missing("\(section.segmentName),\(section.sectionName) lies outside the file") }
        }
        self.data = data
        self.text = text
        functionStarts = MachOParser.functionStarts(from: data).sorted()
        guard !functionStarts.isEmpty else { throw Self.missing("no function starts") }

        let selectors = Self.selectors(in: data, slots: slots, names: names)
        referencedSelectors = Set(selectors.values)
        stubs = Self.stubs(in: data, section: stubSection, selectors: selectors)
        implementations = try Self.implementations(in: data, section: methods, selectors: selectors)
    }

    /// Selector-reference slot → name. A slot holds a plain pointer or a chained
    /// fixup whose target is an address or an offset from the image.
    private static func selectors(
        in data: Data, slots: MachOSectionInfo, names: MachOSectionInfo,
    ) -> [UInt64: String] {
        let base = MachOParser.parseSegments(from: data).first { $0.name == "__TEXT" }?.vmAddr ?? 0
        let namesEnd = Int(names.fileOffset) + Int(names.size)
        var result: [UInt64: String] = [:]
        for offset in stride(from: 0, to: Int(slots.size) - 7, by: 8) {
            let value = data.loadLE(UInt64.self, at: Int(slots.fileOffset) + offset)
            let target = value & ((1 << 36) - 1)
            let address = [value, target, target &+ base].first {
                $0 >= names.address && $0 - names.address < names.size
            }
            guard let address else { continue }
            let start = Int(names.fileOffset) + Int(address - names.address)
            guard let end = data[start ..< namesEnd].firstIndex(of: 0), end > start,
                  let name = String(data: data[start ..< end], encoding: .utf8)
            else { continue }
            result[slots.address + UInt64(offset)] = name
        }
        return result
    }

    /// Each stub begins by loading its selector: `adrp x1 ; ldr x1, [x1, #…]`.
    private static func stubs(
        in data: Data, section: MachOSectionInfo, selectors: [UInt64: String],
    ) -> [UInt64: String] {
        let start = Int(section.fileOffset)
        let code = ARM64Disassembler().disassemble(data.subdata(in: start ..< start + Int(section.size)), at: section.address)
        var result: [UInt64: String] = [:]
        for (page, load) in zip(code, code.dropFirst()) {
            if let slot = CustomFirmwareParavirtGPUCompilerCache.loadPair(page, load), let name = selectors[slot] {
                result[page.address] = name
            }
        }
        return result
    }

    private static func implementations(
        in data: Data, section: MachOSectionInfo, selectors: [UInt64: String],
    ) throws -> [String: Set<UInt64>] {
        var result: [String: Set<UInt64>] = [:]
        let size = Int(section.size)
        var cursor = 0
        while cursor + 8 <= size {
            let list = Int(section.fileOffset) + cursor
            let flags = data.loadLE(UInt32.self, at: list)
            let count = Int(data.loadLE(UInt32.self, at: list + 4))
            // Relative lists whose names go through the selector references.
            guard flags & 0xFFFF_FFFC == 0x8000_000C, count <= (size - cursor - 8) / 12 else {
                throw missing("a method list is not a relative one")
            }
            for index in 0 ..< count {
                let entry = cursor + 8 + index * 12
                func distance(_ field: Int) -> Int64 {
                    Int64(data.loadLE(Int32.self, at: Int(section.fileOffset) + entry + field))
                }
                func target(_ field: Int) -> UInt64 {
                    section.address &+ UInt64(entry + field) &+ UInt64(bitPattern: distance(field))
                }
                // A protocol declares its methods in such lists too, with no
                // implementation.
                if distance(8) != 0, let name = selectors[target(0)] {
                    result[name, default: []].insert(target(8))
                }
            }
            cursor = (cursor + 8 + count * 12 + 7) & ~7
        }
        return result
    }

    /// Every implementation of `selector`, in address order. Empty when no class
    /// of the driver implements it.
    func methods(_ selector: String) throws -> [Method] {
        try (implementations[selector] ?? []).sorted().map { address in
            let end = text.address + text.size
            guard address >= text.address, address < end, address % 4 == 0, functionStarts.contains(address) else {
                throw Self.missing("\(selector) does not start a function")
            }
            let next = min(functionStarts.first { $0 > address } ?? end, end)
            let start = Int(text.fileOffset) + Int(address - text.address)
            let code = ARM64Disassembler().disassemble(
                data.subdata(in: start ..< start + Int(next - address)), at: address,
            )
            guard !code.isEmpty else { throw Self.missing("\(selector) did not decode") }
            let sends = code.compactMap { instruction -> String? in
                guard ["bl", "b"].contains(instruction.mnemonic) else { return nil }
                return CustomFirmwareParavirtGPUCompilerCache.immediate(instruction).flatMap { stubs[$0] }
            }
            return Method(address: address, instructions: code, sends: Set(sends))
        }
    }

    // MARK: - Gaps

    /// The guest patches whose need is read from the driver.
    public static let patches: Set<String> = [
        FirmwareGuestSystemPatchSet.paravirtGPUIndexOffset,
        FirmwareGuestSystemPatchSet.paravirtGPUPrimitiveRestart,
        FirmwareGuestSystemPatchSet.glesUpperLeft,
        FirmwareGuestSystemPatchSet.glesBlitOrientation,
        FirmwareGuestSystemPatchSet.glesPointDraw,
        FirmwareGuestSystemPatchSet.metalVertexIDFormat,
    ]

    /// Why this driver does not need `patch`, or nil when it has the gap that
    /// the patch repairs. Throws when it shows neither.
    public func closedGap(for patch: String) throws -> String? {
        switch patch {
        case FirmwareGuestSystemPatchSet.paravirtGPUIndexOffset: try closedIndexOffset()
        case FirmwareGuestSystemPatchSet.paravirtGPUPrimitiveRestart: try closedPrimitiveRestart()
        case FirmwareGuestSystemPatchSet.glesUpperLeft, FirmwareGuestSystemPatchSet.glesBlitOrientation: try closedAttachmentOrientation()
        case FirmwareGuestSystemPatchSet.glesPointDraw: try closedUsageFlags()
        case FirmwareGuestSystemPatchSet.metalVertexIDFormat: try closedVertexFormats()
        default: throw Self.missing("\(patch) does not depend on it")
        }
    }

    static let indexedDraws = [
        "drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:",
        "drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:",
        "drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:baseVertex:baseInstance:",
    ]
    static let heapOffset = "parentResourceOffset"

    /// Closed when each direct indexed draw adds the buffer's heap offset and
    /// stores no 16-bit field, so that it has no compact command left.
    private func closedIndexOffset() throws -> String? {
        do {
            _ = try CustomFirmwareParavirtGPUIndexOffset.resolve(in: data)
            return nil
        } catch let error as PatcherError {
            guard case .patchSiteNotFound = error else { throw error }
            for selector in Self.indexedDraws {
                let methods = try methods(selector).filter { $0.sends.contains(Self.heapOffset) }
                guard !methods.isEmpty, methods.allSatisfy({ method in
                    !method.instructions.contains { ["strh", "sturh"].contains($0.mnemonic) }
                }) else { throw error }
            }
            return "the GPU driver stores no 16-bit index offset in its indexed draws"
        }
    }

    static let restart = "setPrimitiveRestartEnabled:index:"

    /// Closed when the driver takes the override without sending a command.
    private func closedPrimitiveRestart() throws -> String? {
        do {
            _ = try CustomFirmwareParavirtGPUPrimitiveRestart.resolve(in: data)
            return nil
        } catch let error as PatcherError {
            guard case .patchSiteNotFound = error else { throw error }
            let methods = try methods(Self.restart)
            guard !methods.isEmpty, methods.allSatisfy({ method in
                !method.instructions.contains { $0.isCall || ($0.isJump && !$0.isReturn) }
            }) else { throw error }
            return "the GPU driver sends no command for a primitive restart override"
        }
    }

    static let descriptor = "writeDescriptor"
    static let orientation = "yInvert"

    /// The render pass descriptor's serialiser is the one `writeDescriptor` that
    /// asks for the color attachments. It must send their `yInvert` as well, or
    /// the host draws an upside-down IOSurface. The driver may not name the
    /// selector elsewhere: then what it does with it is not known.
    private func closedAttachmentOrientation() throws -> String? {
        let methods = try methods(Self.descriptor).filter { $0.sends.isSuperset(of: ["colorAttachments", "loadAction"]) }
        guard methods.count == 1, let method = methods.first else {
            throw Self.missing("expected one render pass serialiser, found \(methods.count)")
        }
        if method.sends.contains(Self.orientation) {
            return "the GPU driver sends the attachments' yInvert to the host"
        }
        guard !referencedSelectors.contains(Self.orientation) else {
            throw Self.missing("yInvert is read outside the render pass serialiser")
        }
        return nil
    }

    static let usageFlags = "pipelineFlagsWithVertexVariant:fragmentVariant:"

    /// Metal's own method answers 0, so the flags exist only when the driver
    /// overrides it with something else.
    private func closedUsageFlags() throws -> String? {
        let methods = try methods(Self.usageFlags)
        guard !methods.isEmpty else { return nil }
        let answersZero = methods.map { method in
            let code = method.instructions.filter { $0.mnemonic != "bti" }
            return code.count >= 2 && code[1].isReturn
                && [ARM64Register.x(0), .w(0)].contains { CustomFirmwareParavirtGPUCompilerCache.moves(code[0], register: $0, immediate: 0) }
        }
        if answersZero.allSatisfy(\.self) { return nil }
        guard !answersZero.contains(true) else { throw Self.missing("its classes disagree on the pipeline usage flags") }
        return "the GPU driver reports its own pipeline usage flags"
    }

    /// Metal's serialiser is where the vertex formats are translated. A driver
    /// that does not use it would leave the patch without effect.
    private func closedVertexFormats() throws -> String? {
        guard referencedSelectors.contains("serializeRenderPipelineDescriptor:") else {
            throw Self.missing("it does not use Metal's render pipeline serialiser")
        }
        return nil
    }

    static func missing(_ reason: String) -> PatcherError {
        .patchSiteNotFound("paravirtual GPU driver: \(reason)")
    }
}
