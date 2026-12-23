import Darwin
import Foundation

// MARK: - Guest NVRAM

/// The guest's NVRAM: two banks in `nvram.bin`, beside the boot firmware that a
/// restore wrote there. `vphone-hv` starts the guest with the newest bank and
/// the guest saves to the other one, so the settings that a device keeps in its
/// firmware outlive a restart. A machine without banks starts with an empty one.
enum VPhoneMachineNVRAM {
    /// Banks begin on this boundary in the file.
    private static let alignment = 0x1000

    /// The partition that a bank begins with, and those that can follow it, in
    /// both versions of the format. XNU compares only the beginning of the first
    /// name: some firmware left other bytes after it.
    private static let firstPartitions = ["nvram", "2nvram"]
    private static let otherPartitions = ["system", "2system", "common", "2common"]

    /// Empties every bank in `file` and leaves the boot firmware as it is. For a
    /// machine that gets a new identity: what another machine kept there, a
    /// pending request to its firmware included, is not for this one.
    static func clear(at file: URL) throws {
        let descriptor = open(file.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw VPhoneHostFilePermissions.currentError() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let data = try Data(contentsOf: file, options: .alwaysMapped)
        for bank in banks(in: data) {
            try handle.seek(toOffset: UInt64(bank.lowerBound))
            try handle.write(contentsOf: Data(count: bank.count))
        }
    }

    /// Where the banks are. The region they are in is named in the guest's device
    /// tree, inside a signed firmware image, so a bank is told by its form: a
    /// partition `nvram` and the partitions with variables after it.
    static func banks(in data: Data) -> [Range<Int>] {
        var banks: [Range<Int>] = []
        var offset = 0
        while offset < data.count {
            if let size = bankSize(in: data, at: offset) {
                banks.append(offset ..< offset + size)
                offset += (size + alignment - 1) / alignment * alignment
            } else {
                offset += alignment
            }
        }
        return banks
    }

    private static func bankSize(in data: Data, at start: Int) -> Int? {
        guard let header = partition(in: data, at: start), firstPartitions.contains(where: header.name.hasPrefix) else { return nil }
        var size = header.size
        while let next = partition(in: data, at: start + size), otherPartitions.contains(next.name) {
            size += next.size
        }
        return size
    }

    /// A partition's header is a signature, a checksum over the header, the
    /// partition's size in units of 16 bytes and its name.
    private static func partition(in data: Data, at offset: Int) -> (name: String, size: Int)? {
        guard offset + 16 <= data.count else { return nil }
        let header = [UInt8](data[data.startIndex + offset ..< data.startIndex + offset + 16])
        var sum = header.enumerated().reduce(0) { $1.offset == 1 ? $0 : $0 + Int($1.element) }
        while sum > 0xFF {
            sum = (sum >> 8) + (sum & 0xFF)
        }
        let size = (Int(header[2]) | Int(header[3]) << 8) * 16
        guard header[1] == sum, size >= 16, offset + size <= data.count else { return nil }
        return (String(decoding: header[4...].prefix { $0 != 0 }, as: UTF8.self), size)
    }
}
