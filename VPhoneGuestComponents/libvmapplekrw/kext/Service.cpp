/* SPDX-License-Identifier: MIT */
#include "Service.h"

#define super IOService
OSDefineMetaClassAndStructors(VMAppleKRWService, IOService)

bool VMAppleKRWService::start(IOService *provider) {
    if (!super::start(provider)) {
        return false;
    }
    registerService();
    return true;
}
