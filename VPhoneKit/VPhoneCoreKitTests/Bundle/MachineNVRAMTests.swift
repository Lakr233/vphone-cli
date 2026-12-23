import Foundation
import Testing
@testable import VPhoneCoreKit

/// An `nvram.bin` with boot firmware around the two banks of the guest's NVRAM.
enum NVRAMFixture {
    static let firstBank = 0x9000
    static let bankSize = 0x4000

    static func file(first: String?, second: String?, header: String = "nvram", prefix: String = "") -> Data {
        var data = Data(repeating: 0xA5, count: firstBank)
        data += first.map { bank($0, header: header, prefix: prefix) } ?? Data(count: bankSize)
        data += second.map { bank($0, system: false, header: header, prefix: prefix) } ?? Data(count: bankSize)
        // Erased flash: its checksum fits, and it would be a partition of 1 MB.
        return data + Data(repeating: 0xFF, count: 0x100000)
    }

    /// The banks of a restore have no `system` partition.
    private static func bank(_ variables: String, system: Bool = true, header: String, prefix: String) -> Data {
        var bank = partition(header, size: 0x20)
        if system {
            bank += partition(prefix + "system", size: 0x800)
        }
        bank += partition(prefix + "common", size: bankSize - bank.count, content: variables)
        return bank
    }

    private static func partition(_ name: String, size: Int, content: String = "") -> Data {
        var header = [name.contains("nvram") ? 0x5A : 0x71, 0, UInt8((size / 16) & 0xFF), UInt8((size / 16) >> 8)] + Array(name.utf8)
        header += [UInt8](repeating: 0, count: 16 - header.count)
        var sum = header.reduce(0) { $0 + Int($1) }
        while sum > 0xFF {
            sum = (sum >> 8) + (sum & 0xFF)
        }
        header[1] = UInt8(sum)
        let filled = Data(header) + Data(content.utf8)
        return filled + Data(count: size - filled.count)
    }
}

struct MachineNVRAMTests {
    private func inDirectory(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    @Test func `clearing empties both banks and nothing else`() throws {
        try inDirectory { root in
            let file = root.appendingPathComponent("nvram.bin")
            let empty = NVRAMFixture.file(first: nil, second: nil)
            for (first, second) in [("a=1", "a=2"), ("a=1", nil), (nil, "a=2"), (nil, nil)] as [(String?, String?)] {
                try NVRAMFixture.file(first: first, second: second).write(to: file)
                try VPhoneMachineNVRAM.clear(at: file)
                #expect(try Data(contentsOf: file) == empty)
            }
        }
    }

    @Test(arguments: [("2nvram", "2"), ("nvramcommon", ""), ("2nvramcommo", "2")])
    func `a bank is emptied in both versions, and with other bytes after its name`(header: String, prefix: String) throws {
        try inDirectory { root in
            let file = root.appendingPathComponent("nvram.bin")
            try NVRAMFixture.file(first: "a=1", second: "a=2", header: header, prefix: prefix).write(to: file)
            try VPhoneMachineNVRAM.clear(at: file)
            #expect(try Data(contentsOf: file) == NVRAMFixture.file(first: nil, second: nil))
        }
    }

    /// The end of the bank is what a cut off save lacks, so its partitions are there.
    @Test func `a bank that was not saved completely is emptied too`() throws {
        try inDirectory { root in
            let file = root.appendingPathComponent("nvram.bin")
            var data = NVRAMFixture.file(first: "a=1", second: "a=2")
            let end = NVRAMFixture.firstBank + NVRAMFixture.bankSize
            data.replaceSubrange(end - 64 ..< end - 60, with: Data("half".utf8))
            try data.write(to: file)
            try VPhoneMachineNVRAM.clear(at: file)
            #expect(try Data(contentsOf: file) == NVRAMFixture.file(first: nil, second: nil))
        }
    }

    @Test func `each bank is found, with and without a system partition`() {
        let first = NVRAMFixture.firstBank ..< NVRAMFixture.firstBank + NVRAMFixture.bankSize
        let second = first.upperBound ..< first.upperBound + NVRAMFixture.bankSize
        #expect(VPhoneMachineNVRAM.banks(in: NVRAMFixture.file(first: "a=1", second: "a=2")) == [first, second])
        #expect(VPhoneMachineNVRAM.banks(in: NVRAMFixture.file(first: nil, second: "a=2")) == [second])
    }

    @Test func `a bank that ends with the file is not read past its end`() {
        var data = NVRAMFixture.file(first: "a=1", second: nil).prefix(NVRAMFixture.firstBank + 0x20)
        #expect(VPhoneMachineNVRAM.banks(in: data) == [NVRAMFixture.firstBank ..< NVRAMFixture.firstBank + 0x20])
        data = data.prefix(NVRAMFixture.firstBank + 0x18)
        #expect(VPhoneMachineNVRAM.banks(in: data).isEmpty)
        #expect(VPhoneMachineNVRAM.banks(in: Data()).isEmpty)
    }

    @Test func `a copy with the same identity keeps the NVRAM, one with a new identity starts empty`() throws {
        try inDirectory { root in
            let library = VPhoneLibrary(root: root.appendingPathComponent("machines"))
            let source = try VPhoneBundleOperations.create(
                .init(name: "src", cpuCount: 2, memoryMB: 2048, diskSizeGB: 1),
                in: library,
                resources: .romFixture(in: root),
            )
            let saved = NVRAMFixture.file(first: "a=1", second: "security-mode-change-enable=2")
            try saved.write(to: source.url.appendingPathComponent("nvram.bin"))

            let backup = try VPhoneBundleOperations.clone(bundleNamed: "src", to: "backup", in: library)
            #expect(try Data(contentsOf: backup.url.appendingPathComponent("nvram.bin")) == saved)
            let other = try VPhoneBundleOperations.clone(bundleNamed: "src", to: "other", in: library, newIdentity: true)
            #expect(try Data(contentsOf: other.url.appendingPathComponent("nvram.bin")) == NVRAMFixture.file(first: nil, second: nil))
            #expect(try Data(contentsOf: source.url.appendingPathComponent("nvram.bin")) == saved)

            // Prepared, but never restored.
            try FileManager.default.removeItem(at: source.url.appendingPathComponent("nvram.bin"))
            try VPhoneBundleOperations.clone(bundleNamed: "src", to: "unrestored", in: library, newIdentity: true)
        }
    }
}
