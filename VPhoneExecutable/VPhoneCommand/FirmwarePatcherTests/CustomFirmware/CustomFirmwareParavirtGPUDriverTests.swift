// CustomFirmwareParavirtGPUDriverTests.swift — what the installed GPU driver says about each repair.
//
// The OpenGL ES repairs were tied to cloudOS 26.4 although the driver of 27.2
// has the same gaps, so those guests ran without them. The answer now comes from
// the driver: a gap, a gap that is closed with the fact, or a miss. The fixture
// is a synthetic Mach-O with relative Objective-C methods, selector references,
// message stubs and function starts; no Apple binary is bundled.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

private typealias Driver = CustomFirmwareParavirtGPUDriver
private typealias Set_ = FirmwareGuestSystemPatchSet

private struct DriverFixture {
    enum Step {
        case word(UInt32)
        case code(Data)
        case send(String)
    }

    struct Method {
        var selector: String
        var steps: [Step]
    }

    static let text = 0x1000
    static let stubs = 0x3000
    static let names = 0x4000
    static let lists = 0x5000
    static let starts = 0x6000
    static let references = 0x7000
    static let size = 0x8000
    static let nop: UInt32 = 0xD503_201F

    var methods: [Method]
    /// Selectors the driver names without a method or a stub call of its own.
    var otherReferences: [String] = []
    var functionStarts = true

    // MARK: - Drivers

    static let storeHalf: UInt32 = 0x7900_1408 // strh w8, [x0, #0xa]

    static func method(_ selector: String, _ steps: [Step]) -> Method {
        Method(selector: selector, steps: [.code(ARM64.pacibsp)] + steps + [.code(ARM64.retab)])
    }

    /// A direct indexed draw, with a compact command for each of `sites`.
    static func draw(_ selector: String, sites: [CustomFirmwareParavirtGPUIndexOffset.Site]) -> Method {
        var steps: [Step] = [.send("parentResourceOffset")]
        for site in sites {
            steps += [
                .word(0xB500_0000 | 5 << 5 | 28), // cbnz x28, the full command
                .code(CustomFirmwareParavirtGPUIndexOffset.setup(size: site.compactSize, command: site.compactCommand)),
                .send("getCommandBytesRetry:forCommand:"), .word(storeHalf),
            ]
            steps += [
                .code(CustomFirmwareParavirtGPUIndexOffset.setup(size: site.fullSize, command: site.fullCommand)),
                .send("getCommandBytesRetry:forCommand:"),
            ]
        }
        return method(selector, steps)
    }

    /// The gaps of the cloudOS 26.4 and 27.2 drivers.
    static func withGaps() -> DriverFixture {
        let sites = CustomFirmwareParavirtGPUIndexOffset.sites
        return DriverFixture(methods: [
            draw(Driver.indexedDraws[0], sites: [sites[0]]),
            draw(Driver.indexedDraws[1], sites: [sites[1]]),
            draw(Driver.indexedDraws[2], sites: [sites[2], sites[3]]),
            method(Driver.restart, [
                .code(CustomFirmwareParavirtGPUIndexOffset.setup(size: 8, command: 0x91)),
                .send("getCommandBytesRetry:forCommand:"),
            ]),
            // The compute encoder has a serialiser of the same name.
            method(Driver.descriptor, [.send("dispatchType")]),
            method(Driver.descriptor, [.send("colorAttachments"), .send("loadAction"), .send("textureRef")]),
        ], otherReferences: ["serializeRenderPipelineDescriptor:"])
    }

    mutating func replace(_ selector: String, with steps: [Step]) {
        for index in methods.indices where methods[index].selector == selector {
            methods[index] = Self.method(selector, steps)
        }
    }

    // MARK: - Mach-O

    func build() throws -> Data {
        var data = Data(count: Self.size)
        func write(_ bytes: Data, at offset: Int) {
            data.replaceSubrange(offset ..< offset + bytes.count, with: bytes)
        }
        func put(_ value: UInt32, at offset: Int) { write(ARM64.encodeU32(value), at: offset) }
        func put64(_ value: UInt64, at offset: Int) {
            put(UInt32(truncatingIfNeeded: value), at: offset)
            put(UInt32(truncatingIfNeeded: value >> 32), at: offset + 4)
        }

        // Selector references, their names and one stub each.
        var selectors: [String] = []
        for method in methods {
            selectors.append(method.selector)
            for case let .send(selector) in method.steps { selectors.append(selector) }
        }
        selectors = Array(Set(selectors + otherReferences)).sorted()
        let index = Dictionary(uniqueKeysWithValues: selectors.enumerated().map { ($1, $0) })
        var name = Self.names
        for (position, selector) in selectors.enumerated() {
            let slot = Self.references + position * 8, stub = Self.stubs + position * 32
            write(Data(selector.utf8) + [0], at: name)
            put64(0x0010_0000_0000_0000 | UInt64(name), at: slot) // a chained rebase
            name += selector.utf8.count + 1
            write(try #require(ARM64Encoder.encodeADRP(rd: 1, pc: UInt64(stub), target: UInt64(slot))), at: stub)
            write(try #require(ARM64Encoder.encodeLdrXUnsignedOffset(rt: 1, rn: 1, offset: UInt32(slot & 0xFFF))), at: stub + 4)
        }

        // Code, function starts and the method list.
        for offset in stride(from: Self.text, to: Self.stubs, by: 4) { put(Self.nop, at: offset) }
        put(0x8000_000C, at: Self.lists)
        put(UInt32(methods.count), at: Self.lists + 4)
        var cursor = Self.text, previous = 0
        var starts = Data()
        for (position, method) in methods.enumerated() {
            var delta = cursor - previous
            previous = cursor
            while delta >= 0x80 {
                starts.append(UInt8(delta & 0x7F | 0x80))
                delta >>= 7
            }
            starts.append(UInt8(delta))
            let entry = Self.lists + 8 + position * 12
            let slot = try Self.references + #require(index[method.selector]) * 8
            put(UInt32(bitPattern: Int32(slot - entry)), at: entry)
            put(UInt32(bitPattern: Int32(cursor - (entry + 8))), at: entry + 8)
            for step in method.steps {
                switch step {
                case let .word(word): put(word, at: cursor); cursor += 4
                case let .code(code): write(code, at: cursor); cursor += code.count
                case let .send(selector):
                    let stub = try Self.stubs + #require(index[selector]) * 32
                    write(try #require(ARM64Encoder.encodeBL(from: cursor, to: stub)), at: cursor)
                    cursor += 4
                }
            }
        }
        write(starts, at: Self.starts)

        // The protocol of the encoder declares the same methods without code.
        let declared = (Self.lists + 8 + methods.count * 12 + 7) & ~7
        put(0x8000_000C, at: declared)
        put(UInt32(methods.count), at: declared + 4)
        for (position, method) in methods.enumerated() {
            let entry = declared + 8 + position * 12
            let slot = try Self.references + #require(index[method.selector]) * 8
            put(UInt32(bitPattern: Int32(slot - entry)), at: entry)
        }

        // Load commands.
        put(0xFEED_FACF, at: 0)
        put(0x0100_000C, at: 4)
        put(2, at: 8)
        put(8, at: 12) // MH_BUNDLE
        put(functionStarts ? 3 : 2, at: 16)
        var command = 32
        func segment(_ segmentName: String, from: Int, to: Int, _ sections: [(String, Int, Int)]) {
            put(0x19, at: command)
            put(UInt32(72 + sections.count * 80), at: command + 4)
            write(Data(segmentName.utf8), at: command + 8)
            put64(UInt64(from), at: command + 24)
            put64(UInt64(to - from), at: command + 32)
            put64(UInt64(from), at: command + 40)
            put64(UInt64(to - from), at: command + 48)
            put(UInt32(sections.count), at: command + 64)
            for (position, section) in sections.enumerated() {
                let entry = command + 72 + position * 80
                write(Data(section.0.utf8), at: entry)
                write(Data(segmentName.utf8), at: entry + 16)
                put64(UInt64(section.1), at: entry + 32)
                put64(UInt64(section.2), at: entry + 40)
                put(UInt32(section.1), at: entry + 48)
            }
            command += 72 + sections.count * 80
        }
        segment("__TEXT", from: 0, to: Self.starts, [
            ("__text", Self.text, cursor - Self.text),
            ("__objc_stubs", Self.stubs, selectors.count * 32),
            ("__objc_methname", Self.names, name - Self.names),
            ("__objc_methlist", Self.lists, declared + 8 + methods.count * 12 - Self.lists),
        ])
        segment("__DATA_CONST", from: Self.references, to: Self.size, [("__objc_selrefs", Self.references, selectors.count * 8)])
        if functionStarts {
            put(0x26, at: command) // LC_FUNCTION_STARTS
            put(16, at: command + 4)
            put(UInt32(Self.starts), at: command + 8)
            put(UInt32((starts.count + 8) & ~7), at: command + 12)
            command += 16
        }
        put(UInt32(command - 32), at: 20)
        return data
    }
}

struct CustomFirmwareParavirtGPUDriverTests {
    private static func answer(_ patch: String, _ fixture: DriverFixture) throws -> String? {
        try Driver(data: fixture.build()).closedGap(for: patch)
    }

    /// A miss as the installer reports it: optional, with its reason.
    private static func misses(_ patch: String, _ fixture: DriverFixture) -> Bool {
        do {
            _ = try answer(patch, fixture)
            return false
        } catch {
            return FirmwareGuestPatchResolution.isUnsupportedGLESLayout(error)
        }
    }

    @Test(arguments: Driver.patches.sorted())
    func `A driver with the gap needs the repair`(patch: String) throws {
        #expect(try Self.answer(patch, .withGaps()) == nil)
    }

    @Test func `The driver's own patches do not hide its gaps`() throws {
        var data = try DriverFixture.withGaps().build()
        #expect(try CustomFirmwareParavirtGPUIndexOffset.patch(&data, log: nil).sitesWritten == 4)
        #expect(try CustomFirmwareParavirtGPUPrimitiveRestart.patch(&data, log: nil).state == .patched)
        for patch in Driver.patches {
            #expect(try Driver(data: data).closedGap(for: patch) == nil, "\(patch)")
        }
    }

    // MARK: - Index offset

    @Test func `Indexed draws without a 16-bit field need no index offset repair`() throws {
        var driver = DriverFixture.withGaps()
        for selector in Driver.indexedDraws {
            driver.replace(selector, with: [.send("parentResourceOffset"), .send("getCommandBytesRetry:forCommand:")])
        }
        #expect(try Self.answer(Set_.paravirtGPUIndexOffset, driver)?.contains("16-bit") == true)
    }

    @Test func `One indexed draw that still stores 16 bits is a miss`() {
        var driver = DriverFixture.withGaps()
        for selector in Driver.indexedDraws.dropLast() {
            driver.replace(selector, with: [.send("parentResourceOffset")])
        }
        driver.replace(Driver.indexedDraws[2], with: [.send("parentResourceOffset"), .word(DriverFixture.storeHalf)])
        #expect(Self.misses(Set_.paravirtGPUIndexOffset, driver))
    }

    @Test func `An indexed draw that is gone or ignores the heap offset is a miss`() {
        var driver = DriverFixture.withGaps()
        for selector in Driver.indexedDraws {
            driver.replace(selector, with: [.send("parentResourceOffset")])
        }
        var gone = driver
        gone.methods.removeAll { $0.selector == Driver.indexedDraws[1] }
        #expect(Self.misses(Set_.paravirtGPUIndexOffset, gone))
        driver.replace(Driver.indexedDraws[1], with: [.send("getCommandBytesRetry:forCommand:")])
        #expect(Self.misses(Set_.paravirtGPUIndexOffset, driver))
    }

    // MARK: - Primitive restart

    @Test func `A driver that sends nothing for the restart override needs no suppression`() throws {
        var driver = DriverFixture.withGaps()
        driver.replace(Driver.restart, with: [])
        #expect(try Self.answer(Set_.paravirtGPUPrimitiveRestart, driver)?.contains("sends no command") == true)
    }

    @Test func `Another restart command, or no such method, is a miss`() {
        var driver = DriverFixture.withGaps()
        driver.replace(Driver.restart, with: [
            .code(CustomFirmwareParavirtGPUIndexOffset.setup(size: 8, command: 0x92)),
            .send("getCommandBytesRetry:forCommand:"),
        ])
        #expect(Self.misses(Set_.paravirtGPUPrimitiveRestart, driver))
        driver.methods.removeAll { $0.selector == Driver.restart }
        #expect(Self.misses(Set_.paravirtGPUPrimitiveRestart, driver))
    }

    // MARK: - Orientation

    @Test(arguments: [Set_.glesUpperLeft, Set_.glesBlitOrientation])
    func `A render pass serialiser that sends yInvert needs no orientation repair`(patch: String) throws {
        var driver = DriverFixture.withGaps()
        driver.methods[driver.methods.count - 1] = DriverFixture.method(Driver.descriptor, [
            .send("colorAttachments"), .send("loadAction"), .send("yInvert"),
        ])
        #expect(try Self.answer(patch, driver)?.contains("yInvert") == true)
    }

    @Test(arguments: [Set_.glesUpperLeft, Set_.glesBlitOrientation])
    func `yInvert read elsewhere, and no or two render pass serialisers, are misses`(patch: String) {
        var elsewhere = DriverFixture.withGaps()
        elsewhere.otherReferences.append(Driver.orientation)
        #expect(Self.misses(patch, elsewhere))
        var none = DriverFixture.withGaps()
        none.methods.removeLast()
        #expect(Self.misses(patch, none))
        var two = DriverFixture.withGaps()
        two.methods.append(two.methods[two.methods.count - 1])
        #expect(Self.misses(patch, two))
    }

    // MARK: - Usage flags and vertex formats

    @Test func `Only an override that answers something closes the usage flags gap`() throws {
        let zero = DriverFixture.Method(selector: Driver.usageFlags, steps: [.code(ARM64.movX0_0), .code(ARM64.ret)])
        let flags = DriverFixture.method(Driver.usageFlags, [.send("vertexUsageFlags")])
        var driver = DriverFixture.withGaps()
        driver.methods.append(zero)
        #expect(try Self.answer(Set_.glesPointDraw, driver) == nil)
        driver.methods.append(flags)
        #expect(Self.misses(Set_.glesPointDraw, driver))
        driver.methods.remove(at: driver.methods.count - 2)
        #expect(try Self.answer(Set_.glesPointDraw, driver)?.contains("usage flags") == true)
    }

    @Test func `A driver with a pipeline serialiser of its own is a miss`() {
        var driver = DriverFixture.withGaps()
        driver.otherReferences = []
        #expect(Self.misses(Set_.metalVertexIDFormat, driver))
    }

    // MARK: - Reading

    @Test func `A driver whose methods cannot be bounded or found is a miss for every repair`() throws {
        var driver = DriverFixture.withGaps()
        driver.functionStarts = false
        for patch in Driver.patches { #expect(Self.misses(patch, driver), "\(patch)") }
        var data = try DriverFixture.withGaps().build()
        data.replaceSubrange(DriverFixture.lists ..< DriverFixture.lists + 4, with: ARM64.encodeU32(24)) // absolute methods
        #expect { try Driver(data: data) } throws: { FirmwareGuestPatchResolution.isUnsupportedGLESLayout($0) }
        for length in [0, 31, 400, 0x1800, 0x5004, 0x7004] {
            #expect(throws: PatcherError.self) { try Driver(data: data.prefix(length)) }
        }
    }
}
