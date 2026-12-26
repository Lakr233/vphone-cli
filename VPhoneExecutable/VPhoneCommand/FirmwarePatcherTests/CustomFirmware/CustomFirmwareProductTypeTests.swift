// CustomFirmwareProductTypeTests.swift — the product type an iPhone guest's apps are told.
//
// The iPhone's product-id comes from its own board tree, and its type from
// MobileGestalt's product table in the guest's cache, the table the visionOS
// virtual product is read from too.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

@Suite("iPhone product type for apps")
struct CustomFirmwareProductTypeTests {
    private typealias Node = FlatDeviceTreeNode
    private typealias Products = CustomFirmwareVisionOSVirtualProduct

    /// D47AP's product-id and the type 26.6.2's table gives it.
    private static let iPhone = Data(base64Encoded: "HCd1oBnKXipE5kd6Vv8BDY5u8kg=")!
    private static let iPhoneType: UInt32 = 0x32BF_E8D5
    private static let machine: UInt32 = 0xE474_C033

    private static func identifier(_ byte: UInt8) -> Data { Data(repeating: byte, count: 20) }

    /// MobileGestalt's table: `{identifier, flags, type, 0}`, with other constants around it.
    private static func table(_ products: [(identifier: Data, flags: UInt32, type: UInt32)]) -> Data {
        products.reduce(Data(repeating: 0xFF, count: 64)) {
            $0 + $1.identifier + ARM64.encodeU32($1.flags) + ARM64.encodeU32($1.type) + ARM64.encodeU32(0)
        } + Data(repeating: 0xFF, count: 64)
    }

    private static let own = (Products.virtualMachineProductID, UInt32(1), machine)

    private static func board(model: String = "iPhone17,3", token: Data? = iPhone, flags: UInt16 = 0) -> Data {
        var product: [(String, Data)] = [("product-name", Data("iPhone 16\0".utf8))]
        if let token { product.append(("product-id", token)) }
        return Node("device-tree", [("model", Data((model + "\0").utf8))], children: [
            Node("chosen"),
            Node("product", product, flags: ["product-id": flags]),
        ]).serialized
    }

    // MARK: - The board's product-id

    @Test func `the board tree gives the iPhone's own product-id`() throws {
        #expect(try DeviceTreePatcher.iPhoneProductID(from: Self.board()) == Self.iPhone)
    }

    @Test func `other families, the VM's own product and malformed tokens are refused`() {
        for tree in [Self.board(model: "AudioAccessory5,1"), Self.board(model: "iPad16,3"),
                     Self.board(token: Products.virtualMachineProductID), Self.board(token: nil),
                     Self.board(token: Data(repeating: 1, count: 19)), Self.board(token: Data(repeating: 1, count: 21)),
                     Self.board(flags: 0x8000)] {
            #expect(throws: (any Error).self) { try DeviceTreePatcher.iPhoneProductID(from: tree) }
        }
        let duplicate = Node("device-tree", [("model", Data("iPhone17,3\0".utf8))], children: [
            Node("product", [("product-id", Self.iPhone), ("product-id", Self.iPhone)]),
        ]).serialized
        #expect(throws: (any Error).self) { try DeviceTreePatcher.iPhoneProductID(from: duplicate) }
    }

    // MARK: - Its type

    @Test func `the type is the one the table gives the iPhone's product-id`() throws {
        let products = try Products.products(in: Self.table([
            (Self.identifier(1), 0, 0x1111_1111), (Self.iPhone, 0, Self.iPhoneType), Self.own, (Self.identifier(2), 1, 2),
        ]))
        #expect(try CustomFirmwareProductType.type(of: Self.iPhone, in: products) == Self.iPhoneType)
    }

    @Test func `a product the table lacks, or lists as virtual, is refused`() throws {
        let products = try Products.products(in: Self.table([
            (Self.identifier(1), 0, 1), Self.own, (Self.identifier(2), 1, 2),
        ]))
        #expect(throws: PatcherError.self) { try CustomFirmwareProductType.type(of: Self.iPhone, in: products) }
        #expect(throws: PatcherError.self) { try CustomFirmwareProductType.type(of: Self.identifier(2), in: products) }
        #expect(throws: PatcherError.self) {
            try CustomFirmwareProductType.type(of: Products.virtualMachineProductID, in: products)
        }
    }

    @Test func `the table is read from the guest's cache`() throws {
        let gestalt = SyntheticProgram(constants: Self.table([(Self.iPhone, 0, Self.iPhoneType), Self.own])) { _ in ARM64.ret }
        let image = SyntheticDyldCache.Image(installName: Products.mobileGestalt, contents: { try gestalt.data(at: $0) })
        try SyntheticDyldCache(images: [image]).withDirectory { directory in
            let chunks = try DyldSharedCacheChunkSet(directory: directory)
            #expect(try CustomFirmwareProductType.type(of: Self.iPhone, in: chunks) == Self.iPhoneType)
        }
        try SyntheticDyldCache(images: [.init(installName: "/usr/lib/libother.dylib")]).withDirectory { directory in
            let chunks = try DyldSharedCacheChunkSet(directory: directory)
            #expect(throws: (any Error).self) { try CustomFirmwareProductType.type(of: Self.iPhone, in: chunks) }
        }
    }

    // MARK: - What the hook reads

    @Test func `the configuration carries the type and the product-id`() throws {
        let data = try CustomFirmwareProductType.configuration(type: Self.iPhoneType, productID: Self.iPhone)
        let plist = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(plist["ProductType"] as? Int == Int(Self.iPhoneType))
        #expect(plist["ProductID"] as? Data == Self.iPhone)
        #expect(plist.count == 2)
    }
}
