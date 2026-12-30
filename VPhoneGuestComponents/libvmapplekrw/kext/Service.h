/* SPDX-License-Identifier: MIT */
#ifndef VMAPPLEKRW_SERVICE_H
#define VMAPPLEKRW_SERVICE_H

#include <IOKit/IOService.h>

class VMAppleKRWService : public IOService {
    OSDeclareDefaultStructors(VMAppleKRWService)

public:
    virtual bool start(IOService *provider) APPLE_KEXT_OVERRIDE;
};

#endif /* VMAPPLEKRW_SERVICE_H */
