/* SPDX-License-Identifier: MIT */
#ifndef OPENKRW_SERVICE_H
#define OPENKRW_SERVICE_H

#include <IOKit/IOService.h>
#include <IOKit/IOBufferMemoryDescriptor.h>
#include <stdint.h>

class OpenKRWService : public IOService {
    OSDeclareDefaultStructors(OpenKRWService)

public:
    static constexpr uint32_t kMaxPersistentAllocs = 64U;

    struct PersistentAlloc {
        IOBufferMemoryDescriptor *desc;
        uint64_t kva;
        uint64_t pa;
        uint64_t size;
        uint32_t handle;
        bool in_use;
    };

    virtual bool init(OSDictionary *dictionary = nullptr) APPLE_KEXT_OVERRIDE;
    virtual bool start(IOService *provider) APPLE_KEXT_OVERRIDE;
    virtual void stop(IOService *provider) APPLE_KEXT_OVERRIDE;
    virtual void free() APPLE_KEXT_OVERRIDE;

    bool retainPersistentAlloc(IOBufferMemoryDescriptor *desc, uint64_t kva, uint64_t pa, uint64_t size, uint32_t handle);
    bool releasePersistentAlloc(uint64_t kva_or_handle, bool by_handle);

private:
    volatile int m_persist_lock;
    PersistentAlloc m_persist[kMaxPersistentAllocs];

    void lockPersist();
    void unlockPersist();
};

#endif /* OPENKRW_SERVICE_H */
