/* SPDX-License-Identifier: MIT */
#ifndef VMAPPLEKRW_USERCLIENT_H
#define VMAPPLEKRW_USERCLIENT_H

#include <IOKit/IOUserClient.h>

class VMAppleKRWUserClient : public IOUserClient {
    OSDeclareDefaultStructors(VMAppleKRWUserClient)

public:
    virtual bool initWithTask(
        task_t owningTask,
        void *securityID,
        UInt32 type,
        OSDictionary *properties) APPLE_KEXT_OVERRIDE;

    virtual IOReturn clientClose() APPLE_KEXT_OVERRIDE;

    virtual IOReturn externalMethod(
        uint32_t selector,
        IOExternalMethodArguments *arguments,
        IOExternalMethodDispatch *dispatch = nullptr,
        OSObject *target = nullptr,
        void *reference = nullptr) APPLE_KEXT_OVERRIDE;
};

#endif /* VMAPPLEKRW_USERCLIENT_H */
