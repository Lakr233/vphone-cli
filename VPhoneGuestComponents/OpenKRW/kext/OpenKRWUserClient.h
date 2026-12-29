/* SPDX-License-Identifier: MIT */
#ifndef OPENKRW_USERCLIENT_H
#define OPENKRW_USERCLIENT_H

#include <IOKit/IOUserClient.h>
#include <IOKit/IOBufferMemoryDescriptor.h>
#include <openkrw/openkrw_abi.h>
#include "OpenKRWService.h"

class OpenKRWUserClient : public IOUserClient {
    OSDeclareDefaultStructors(OpenKRWUserClient)

public:
    static constexpr uint32_t kMaxSessionAllocs = 64U;

    struct SessionAlloc {
        IOBufferMemoryDescriptor *desc;
        uint64_t kva;
        uint64_t pa;
        uint64_t size;
        uint32_t flags;
        uint32_t handle;
        bool in_use;
    };

    virtual bool initWithTask(
        task_t owningTask,
        void *securityID,
        UInt32 type,
        OSDictionary *properties) APPLE_KEXT_OVERRIDE;

    virtual bool start(IOService *provider) APPLE_KEXT_OVERRIDE;
    virtual IOReturn clientClose() APPLE_KEXT_OVERRIDE;
    virtual IOReturn clientDied() APPLE_KEXT_OVERRIDE;
    virtual void stop(IOService *provider) APPLE_KEXT_OVERRIDE;
    virtual void free() APPLE_KEXT_OVERRIDE;

    virtual IOReturn clientMemoryForType(
        UInt32 type,
        IOOptionBits *options,
        IOMemoryDescriptor **memory) APPLE_KEXT_OVERRIDE;

    virtual IOReturn externalMethod(
        uint32_t selector,
        IOExternalMethodArguments *arguments,
        IOExternalMethodDispatch *dispatch = nullptr,
        OSObject *target = nullptr,
        void *reference = nullptr) APPLE_KEXT_OVERRIDE;

private:
    OpenKRWService *m_provider;
    task_t m_task;
    bool m_allow_rw;
    bool m_allow_ro;

    volatile int m_lock;
    IOBufferMemoryDescriptor *m_arena;
    void *m_arena_kva;
    uint64_t m_arena_size;

    SessionAlloc m_allocs[kMaxSessionAllocs];
    uint32_t m_next_handle;

    void lockState();
    void unlockState();

    IOReturn ensureArena();
    void cleanupSessionAllocs();
    bool checkEntitlementTrue(task_t task, const char *key);

    IOReturn doGetInfo(IOExternalMethodArguments *args);
    IOReturn doKRead(IOExternalMethodArguments *args);
    IOReturn doKWrite(IOExternalMethodArguments *args);
    IOReturn doPhysRead(IOExternalMethodArguments *args);
    IOReturn doPhysWrite(IOExternalMethodArguments *args);
    IOReturn doKVToPhys(IOExternalMethodArguments *args);
    IOReturn doWalkPT(IOExternalMethodArguments *args);
    IOReturn doScan(IOExternalMethodArguments *args);
    IOReturn doWalkChain(IOExternalMethodArguments *args);
    IOReturn doPACOp(IOExternalMethodArguments *args);
    IOReturn doReadSysReg(IOExternalMethodArguments *args);
    IOReturn doKAlloc(IOExternalMethodArguments *args);
    IOReturn doKFree(IOExternalMethodArguments *args);
    IOReturn doBatch(IOExternalMethodArguments *args);

    IOReturn allocBuffer(uint64_t size, uint32_t flags, openkrw_alloc_info_t *out_info);
    IOReturn freeBuffer(uint64_t kva_or_handle, bool by_handle);
    IOReturn executeBatchOp(openkrw_batch_op_t *op, void *arena_base, size_t arena_size);
};

#endif /* OPENKRW_USERCLIENT_H */
