// VPhoneProductTypeConfig.h — the product type libvphoneproducttype answers with.
//
// `/usr/lib/libvphoneproducttype.plist`, beside the dylib: apps are sandboxed,
// and /usr/lib is a directory every process that loads the dylib can read.
// cfw install writes it from MobileGestalt's own product table:
//
//     ProductType  (integer)  The 32-bit type MobileGestalt's table gives the
//                             iPhone's own /product/product-id. Required.
//     ProductID    (data)     That product-id, 20 bytes. For the log only.
//
// No file, or no usable ProductType, leaves MGGetProductType alone.

#ifndef VPHONE_PRODUCT_TYPE_CONFIG_H
#define VPHONE_PRODUCT_TYPE_CONFIG_H

#include <CoreFoundation/CoreFoundation.h>
#include <stdbool.h>
#include <stdint.h>

#define VP_PRODUCT_TYPE_CONFIG "/usr/lib/libvphoneproducttype.plist"

/// The ProductType of a configuration's bytes: a nonzero integer that fits in
/// 32 bits. False for anything else, including a plist that is not a
/// dictionary.
bool vpProductTypeFromPlist(CFDataRef plist, uint32_t *type);

/// The ProductType of the file at `path`, read as `vpProductTypeFromPlist`
/// reads it. False when the file is absent or unreadable.
bool vpProductTypeFromFile(const char *path, uint32_t *type);

#endif
