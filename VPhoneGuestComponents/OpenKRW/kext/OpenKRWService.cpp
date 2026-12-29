/* SPDX-License-Identifier: MIT */
#include "OpenKRWService.h"
#include "OpenKRWArch.h"
#include "OpenKRWSafeMem.h"
#include <IOKit/IOLib.h>

#define super IOService
OSDefineMetaClassAndStructors(OpenKRWService, IOService)

void OpenKRWService::lockPersist() {
    while (__atomic_test_and_set(&m_persist_lock, __ATOMIC_ACQUIRE)) {
        openkrw_arch_yield();
    }
}

void OpenKRWService::unlockPersist() {
    __atomic_clear(&m_persist_lock, __ATOMIC_RELEASE);
}

bool OpenKRWService::init(OSDictionary *dictionary) {
    if (!super::init(dictionary)) {
        return false;
    }
    m_persist_lock = 0;
    openkrw::zero_bytes(m_persist, sizeof(m_persist));
    return true;
}

bool OpenKRWService::start(IOService *provider) {
    if (!super::start(provider)) {
        return false;
    }
    registerService();
    IOLog("OpenKRW: service started\n");
    return true;
}

void OpenKRWService::stop(IOService *provider) {
    IOLog("OpenKRW: service stopped\n");
    super::stop(provider);
}

void OpenKRWService::free() {
    for (uint32_t i = 0; i < kMaxPersistentAllocs; i++) {
        if (m_persist[i].in_use && m_persist[i].desc) {
            m_persist[i].desc->release();
            m_persist[i].desc = nullptr;
            m_persist[i].in_use = false;
        }
    }
    super::free();
}

bool OpenKRWService::retainPersistentAlloc(
    IOBufferMemoryDescriptor *desc,
    uint64_t kva,
    uint64_t pa,
    uint64_t size,
    uint32_t handle)
{
    if (!desc) {
        return false;
    }
    lockPersist();
    bool stored = false;
    for (uint32_t i = 0; i < kMaxPersistentAllocs; i++) {
        if (!m_persist[i].in_use) {
            m_persist[i].desc = desc;
            m_persist[i].kva = kva;
            m_persist[i].pa = pa;
            m_persist[i].size = size;
            m_persist[i].handle = handle;
            m_persist[i].in_use = true;
            stored = true;
            break;
        }
    }
    unlockPersist();
    return stored;
}

bool OpenKRWService::releasePersistentAlloc(uint64_t kva_or_handle, bool by_handle) {
    IOBufferMemoryDescriptor *to_release = nullptr;
    lockPersist();
    for (uint32_t i = 0; i < kMaxPersistentAllocs; i++) {
        if (!m_persist[i].in_use) {
            continue;
        }
        bool match = by_handle
            ? (static_cast<uint64_t>(m_persist[i].handle) == kva_or_handle)
            : (m_persist[i].kva == kva_or_handle);
        if (match) {
            to_release = m_persist[i].desc;
            m_persist[i].desc = nullptr;
            m_persist[i].kva = 0;
            m_persist[i].pa = 0;
            m_persist[i].size = 0;
            m_persist[i].handle = 0;
            m_persist[i].in_use = false;
            break;
        }
    }
    unlockPersist();

    if (to_release) {
        to_release->release();
        return true;
    }
    return false;
}
