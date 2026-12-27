// libvphoneproducttype.c — tell a process the product type of the iPhone the guest is.
//
// MGGetProductType() looks the device tree's 20-byte /product/product-id up in
// MobileGestalt's product table and returns the 32-bit type of the record it
// finds. An iPhone guest keeps the research VM's product-id, whose type the UI
// frameworks do not know, so they fall back to their smallest layouts: the Phone
// keypad gets 67-point keys with no gaps, and UIScreen's screenSizeCategory is 0.
//
// Presenting the iPhone's own product-id in the device tree fixes the layouts
// but also turns on the iPhone's hardware paths everywhere: backboardd aborts
// creating a secure indicator light manager for hardware the VM does not have
// ("Failed to create SILManager"), SpringBoard raises on its camera indicator
// layer, and the guest reboots in a loop. This answers MGGetProductType alone,
// with the iPhone's type, in the processes SystemHook loads it into: apps,
// SpringBoard and backboardd. The product-id, MGIsDeviceOfType and every other
// MobileGestalt answer stay the VM's, and with them the secure indicator stays
// off: backboardd and SpringBoard measured stable with this type, also with the
// camera running.
//
// The type is the iPhone's, read from VPhoneProductTypeConfig.h's file, which
// cfw install writes from MobileGestalt's own table. Without the file nothing
// is detoured.

#include "VPhoneProductTypeConfig.h"
#include "../MISFix/MISFixConfig.h"
#include "../MISFix/MISFixDetour.h"

#include <stdint.h>

// Named, not looked up: dyld interposes dlsym (see MISFixDetour.h).
extern uint32_t MGGetProductType(void);

static uint32_t vpProductType;
static uint32_t (*vpOriginalProductType)(void);

static uint32_t vpProductTypeHook(void) { return vpProductType; }

__attribute__((constructor)) static void vpInstallProductType(void) {
    uint32_t type = 0;
    if (!vpProductTypeFromFile(VP_PRODUCT_TYPE_CONFIG, &type)) return;
    vpProductType = type;
    MISFixDetourResult result = MISFixDetour("MGGetProductType", (void *)&MGGetProductType,
                                             (void *)vpProductTypeHook, (void **)&vpOriginalProductType);
    if (result == MISFixDetourOK) {
        MISFixNote("product type: MGGetProductType answers 0x%08x", type);
    } else {
        MISFixNote("product type: MGGetProductType not detoured: %s", MISFixDetourDescribe(result));
    }
}
