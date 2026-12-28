import Foundation
import MobileRestoreCore
import Testing

/// Framing and chunk-size policy tests for binary FileData transfers in restore.c.
struct RestoreFileDataFramingTests {
    private static let defaultChunkSize = VPHONE_RESTORE_DEFAULT_FILE_DATA_CHUNK_SIZE
    private static let maxChunkSize = VPHONE_RESTORE_MAX_FILE_DATA_CHUNK_SIZE

    private func chunkSize(for plistObject: Any, format: PropertyListSerialization.PropertyListFormat = .xml) throws -> UInt32 {
        let data = try PropertyListSerialization.data(fromPropertyList: plistObject, format: format, options: 0)
        return data.withUnsafeBytes { raw in
            vphone_restore_file_data_chunk_size(raw.baseAddress, raw.count)
        }
    }

    private func encodeFrame(_ payload: Data?) throws -> Data {
        var outPtr: UnsafeMutablePointer<UInt8>?
        var outSize = 0
        let rc: Int32 = if let payload {
            payload.withUnsafeBytes { raw in
                let base = raw.baseAddress ?? UnsafeRawPointer(bitPattern: 1)!
                return vphone_restore_encode_file_data_frame(base, raw.count, &outPtr, &outSize)
            }
        } else {
            vphone_restore_encode_file_data_frame(nil, 0, &outPtr, &outSize)
        }
        #expect(rc == 0)
        let ptr = try #require(outPtr)
        defer { vphone_restore_free_buffer(ptr) }
        return Data(bytes: ptr, count: outSize)
    }

    // MARK: - DataChunkSize negotiation

    @Test func `keeps 8 KiB default when Arguments or DataChunkSize is absent`() throws {
        #expect(try chunkSize(for: [:]) == Self.defaultChunkSize)
        #expect(try chunkSize(for: ["Arguments": [:]]) == Self.defaultChunkSize)
        #expect(try chunkSize(for: ["Arguments": ["ImageName": "Cryptex1,SystemOS"]]) == Self.defaultChunkSize)
        #expect(try chunkSize(for: ["Arguments": ["DataChunkSize": "131072"]]) == Self.defaultChunkSize)
        #expect(try chunkSize(for: ["Arguments": ["DataChunkSize": 0]]) == Self.defaultChunkSize)
        #expect(try chunkSize(for: ["Arguments": ["DataChunkSize": -8192]]) == Self.defaultChunkSize)
        #expect(vphone_restore_file_data_chunk_size(nil, 0) == Self.defaultChunkSize)
    }

    @Test func `honors device DataChunkSize in XML and binary plists and clamps at 256 KiB`() throws {
        #expect(try chunkSize(for: ["Arguments": ["DataChunkSize": 4096]], format: .xml) == 4096)
        #expect(try chunkSize(for: ["Arguments": ["DataChunkSize": 8192]], format: .xml) == 8192)
        #expect(try chunkSize(for: ["Arguments": ["DataChunkSize": 131_072]], format: .xml) == 131_072)
        #expect(try chunkSize(for: ["Arguments": ["DataChunkSize": 131_072]], format: .binary) == 131_072)
        #expect(try chunkSize(for: ["Arguments": ["DataChunkSize": 262_144]], format: .xml) == Self.maxChunkSize)
        #expect(try chunkSize(for: ["Arguments": ["DataChunkSize": 1_048_576]], format: .xml) == Self.maxChunkSize)
    }

    // MARK: - Single-frame binary plist wire layout

    @Test func `encodes FileData chunks as length-prefixed binary plists across sizes including AEA1 header`() throws {
        let sizes = [0, 4, 8192, 131_072, 262_144]
        for size in sizes {
            var payload = Data((0 ..< size).map { UInt8(truncatingIfNeeded: ($0 &* 37) ^ 0xA5) })
            if size >= 4 {
                payload.replaceSubrange(0 ..< 4, with: Data("AEA1".utf8))
            }

            let frame = try encodeFrame(payload)
            #expect(frame.count > 12)

            let beLength = frame.prefix(4).withUnsafeBytes { raw in
                raw.loadUnaligned(as: UInt32.self).bigEndian
            }
            let body = Data(frame.dropFirst(4))
            #expect(Int(beLength) == body.count)
            #expect(body.prefix(8) == Data("bplist00".utf8))

            var format = PropertyListSerialization.PropertyListFormat.xml
            let decoded = try PropertyListSerialization.propertyList(
                from: body,
                options: [],
                format: &format
            ) as? [String: Any]
            #expect(format == .binary)
            let decodedData = try #require(decoded?["FileData"] as? Data)
            #expect(decodedData == payload)
            #expect(decoded?.count == 1)
        }
    }

    @Test func `encodes FileDataDone marker as length-prefixed binary plist`() throws {
        let frame = try encodeFrame(nil)
        #expect(frame.count > 12)

        let beLength = frame.prefix(4).withUnsafeBytes { raw in
            raw.loadUnaligned(as: UInt32.self).bigEndian
        }
        let body = Data(frame.dropFirst(4))
        #expect(Int(beLength) == body.count)
        #expect(body.prefix(8) == Data("bplist00".utf8))

        var format = PropertyListSerialization.PropertyListFormat.xml
        let decoded = try PropertyListSerialization.propertyList(
            from: body,
            options: [],
            format: &format
        ) as? [String: Any]
        #expect(format == .binary)
        #expect(decoded?["FileDataDone"] as? Bool == true)
        #expect(decoded?.count == 1)
    }
}
