import Foundation
import Testing
@testable import VPhoneCoreKit

struct VPhoneBTSnoopWriterTests {
    private static let header = Data([0x62, 0x74, 0x73, 0x6e, 0x6f, 0x6f, 0x70, 0x00, 0, 0, 0, 1, 0, 0, 0x03, 0xea])

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("btsnoop-\(UUID().uuidString)")
    }

    private func hex(_ string: String) -> Data {
        Data(string.split(separator: " ").map { UInt8($0, radix: 16)! })
    }

    @Test func `the worked example gives exactly its bytes`() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try VPhoneBTSnoopWriter(url: url, now: { Date(timeIntervalSince1970: 0) })
        try writer.record(VPhoneH4Packet(hex("01 03 0c 00")), direction: .sent)
        try writer.record(VPhoneH4Packet(hex("04 0e 04 01 03 0c 00")), direction: .received)
        try writer.record(VPhoneH4Packet(hex("02 01 00 01 00 ff")), direction: .sent)
        try writer.record(VPhoneH4Packet(hex("03 00 01 02 aa bb")), direction: .received)
        writer.close()
        let expected = Self.header
            + hex("00 00 00 04 00 00 00 04 00 00 00 02 00 00 00 00 00 dc dd b3 0f 2f 80 00 01 03 0c 00")
            + hex("00 00 00 07 00 00 00 07 00 00 00 03 00 00 00 00 00 dc dd b3 0f 2f 80 00 04 0e 04 01 03 0c 00")
            + hex("00 00 00 06 00 00 00 06 00 00 00 00 00 00 00 00 00 dc dd b3 0f 2f 80 00 02 01 00 01 00 ff")
            + hex("00 00 00 06 00 00 00 06 00 00 00 01 00 00 00 00 00 dc dd b3 0f 2f 80 00 03 00 01 02 aa bb")
        #expect(try Data(contentsOf: url) == expected)
    }

    @Test func `a writer on a file with records leaves only the header`() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let first = try VPhoneBTSnoopWriter(url: url)
        try first.record(VPhoneH4Packet(hex("01 03 0c 00")), direction: .sent)
        first.close()
        let second = try VPhoneBTSnoopWriter(url: url)
        second.close()
        #expect(try Data(contentsOf: url) == Self.header)
    }

    @Test func `a writer replaces an open world-readable file with an owner-only one`() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let old = open(url.path, O_RDWR | O_CREAT | O_EXCL, 0o666)
        try #require(old >= 0)
        defer { Darwin.close(old) }
        #expect(fchmod(old, 0o666) == 0)
        let writer = try VPhoneBTSnoopWriter(url: url)
        try writer.record(VPhoneH4Packet(hex("01 03 0c 00")), direction: .sent)
        writer.close()
        var info = stat()
        #expect(stat(url.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
        var byte: UInt8 = 0
        #expect(pread(old, &byte, 1, 0) == 0)
    }
}
