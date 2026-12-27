// CustomFirmwareProductType.swift — The product type an iPhone guest's apps are told.
//
// MGGetProductType looks the device tree's product-id up in MobileGestalt's
// product table. An iPhone guest presents the research VM's product-id, whose
// type the UI frameworks do not know, so they take their smallest layouts.
// Presenting the iPhone's own product-id in the tree turns on its hardware
// paths too, and backboardd aborts on a secure indicator the VM does not have.
// libvphoneproducttype therefore answers MGGetProductType alone, in apps, with
// the type the same table gives the iPhone's own product-id. The type is read
// here from the guest's own cache, so a release that renumbers its products is
// answered by its own files.

import Foundation
import VPhonePatchKit

public enum CustomFirmwareProductType {
    private typealias Products = CustomFirmwareVisionOSVirtualProduct

    /// The type MobileGestalt's table gives `productID`.
    public static func type(of productID: Data, in chunks: DyldSharedCacheChunkSet) throws -> UInt32 {
        try type(of: productID, in: Products.products(in: Products.constants(of: Products.mobileGestalt, in: chunks)))
    }

    static func type(of productID: Data, in products: [CustomFirmwareVisionOSVirtualProduct.Product]) throws -> UInt32 {
        let matching = products.filter { $0.identifier == productID }
        guard matching.count == 1, let product = matching.first else {
            throw PatcherError.patchSiteNotFound("MobileGestalt's product table has no record for the iPhone's product-id")
        }
        guard !product.isVirtual else {
            throw PatcherError.patchSiteNotFound("MobileGestalt's product table names the iPhone's product-id as a virtual product")
        }
        return product.type
    }

    /// What libvphoneproducttype reads, at `FirmwareGuestSystemPatchSet.productTypeConfigPath`.
    public static func configuration(type: UInt32, productID: Data) throws -> Data {
        try PropertyListSerialization.data(
            fromPropertyList: ["ProductType": Int(type), "ProductID": productID] as [String: Any],
            format: .binary, options: 0,
        )
    }
}
