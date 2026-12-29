/* SPDX-License-Identifier: MIT */
#include "OpenKRWUserClient.h"
#include "OpenKRWArch.h"
#include "OpenKRWCore.h"
#include "OpenKRWSafeMem.h"

#include <IOKit/IOLib.h>
#include <libkern/c++/OSBoolean.h>

#define super IOUserClient
OSDefineMetaClassAndStructors(OpenKRWUserClient, IOUserClient)

void OpenKRWUserClient::lockState() {
    while (__atomic_test_and_set(&m_lock, __ATOMIC_ACQUIRE)) {
        openkrw_arch_yield();
    }
}

void OpenKRWUserClient::unlockState() {
    __atomic_clear(&m_lock, __ATOMIC_RELEASE);
}

bool OpenKRWUserClient::checkEntitlementTrue(task_t task, const char *key) {
    OSObject *ent = copyClientEntitlement(task, key);
    if (!ent) {
        return false;
    }
    OSBoolean *b = OSDynamicCast(OSBoolean, ent);
    bool allowed = (b != nullptr && b->isTrue());
    ent->release();
    return allowed;
}

bool OpenKRWUserClient::initWithTask(
    task_t owningTask,
    void *securityID,
    UInt32 type,
    OSDictionary *properties)
{
    if (!super::initWithTask(owningTask, securityID, type, properties)) {
        return false;
    }

    m_provider = nullptr;
    m_task = owningTask;
    m_allow_rw = false;
    m_allow_ro = false;
    m_lock = 0;
    m_arena = nullptr;
    m_arena_kva = nullptr;
    m_arena_size = 0;
    m_next_handle = 1U;
    openkrw::zero_bytes(m_allocs, sizeof(m_allocs));

    if (!owningTask) {
        return false;
    }

    if (checkEntitlementTrue(owningTask, OPENKRW_ENTITLEMENT_ALLOW)) {
        m_allow_rw = true;
        m_allow_ro = true;
    } else if (checkEntitlementTrue(owningTask, OPENKRW_ENTITLEMENT_READONLY)) {
        m_allow_ro = true;
    } else {
        return false;
    }

    return true;
}

bool OpenKRWUserClient::start(IOService *provider) {
    if (!super::start(provider)) {
        return false;
    }
    m_provider = OSDynamicCast(OpenKRWService, provider);
    if (!m_provider) {
        return false;
    }
    return true;
}

void OpenKRWUserClient::cleanupSessionAllocs() {
    IOBufferMemoryDescriptor *to_release[kMaxSessionAllocs];
    uint32_t release_count = 0;

    lockState();
    for (uint32_t i = 0; i < kMaxSessionAllocs; i++) {
        if (!m_allocs[i].in_use) {
            continue;
        }
        IOBufferMemoryDescriptor *desc = m_allocs[i].desc;
        uint64_t kva = m_allocs[i].kva;
        uint64_t pa = m_allocs[i].pa;
        uint64_t sz = m_allocs[i].size;
        uint32_t flags = m_allocs[i].flags;
        uint32_t handle = m_allocs[i].handle;

        m_allocs[i].desc = nullptr;
        m_allocs[i].kva = 0;
        m_allocs[i].pa = 0;
        m_allocs[i].size = 0;
        m_allocs[i].flags = 0;
        m_allocs[i].handle = 0;
        m_allocs[i].in_use = false;

        if (!desc) {
            continue;
        }
        if ((flags & OPENKRW_ALLOC_PERSISTENT) && m_provider &&
            m_provider->retainPersistentAlloc(desc, kva, pa, sz, handle)) {
            continue;
        }
        to_release[release_count++] = desc;
    }
    unlockState();

    for (uint32_t i = 0; i < release_count; i++) {
        to_release[i]->release();
    }
}

IOReturn OpenKRWUserClient::clientClose() {
    cleanupSessionAllocs();
    if (!isInactive()) {
        terminate();
    }
    return kIOReturnSuccess;
}

IOReturn OpenKRWUserClient::clientDied() {
    return clientClose();
}

void OpenKRWUserClient::stop(IOService *provider) {
    cleanupSessionAllocs();
    super::stop(provider);
}

void OpenKRWUserClient::free() {
    cleanupSessionAllocs();
    if (m_arena) {
        m_arena->release();
        m_arena = nullptr;
        m_arena_kva = nullptr;
        m_arena_size = 0;
    }
    super::free();
}

IOReturn OpenKRWUserClient::ensureArena() {
    lockState();
    bool exists = (m_arena != nullptr);
    unlockState();
    if (exists) {
        return kIOReturnSuccess;
    }

    const uint32_t page_sz = openkrw::detect_page_size();
    IOBufferMemoryDescriptor *buf = IOBufferMemoryDescriptor::inTaskWithOptions(
        kernel_task,
        kIOMemoryKernelUserShared | kIODirectionInOut,
        OPENKRW_DEFAULT_ARENA_SIZE,
        page_sz);
    if (!buf) {
        return kIOReturnNoMemory;
    }

    void *kva = buf->getBytesNoCopy();
    if (!kva) {
        buf->release();
        return kIOReturnVMError;
    }
    openkrw::zero_bytes(kva, OPENKRW_DEFAULT_ARENA_SIZE);

    bool installed = false;
    lockState();
    if (!m_arena) {
        m_arena = buf;
        m_arena_kva = kva;
        m_arena_size = OPENKRW_DEFAULT_ARENA_SIZE;
        installed = true;
    }
    unlockState();

    if (!installed) {
        buf->release();
    }
    return kIOReturnSuccess;
}

IOReturn OpenKRWUserClient::clientMemoryForType(
    UInt32 type,
    IOOptionBits *options,
    IOMemoryDescriptor **memory)
{
    if (!options || !memory) {
        return kIOReturnBadArgument;
    }
    if (type != kOpenKRWMemoryArena) {
        return kIOReturnUnsupported;
    }
    IOReturn kr = ensureArena();
    if (kr != kIOReturnSuccess) {
        return kr;
    }

    lockState();
    IOBufferMemoryDescriptor *arena = m_arena;
    if (arena) {
        arena->retain();
    }
    unlockState();

    if (!arena) {
        return kIOReturnNoMemory;
    }

    *options = 0U;
    *memory = arena;
    return kIOReturnSuccess;
}

IOReturn OpenKRWUserClient::externalMethod(
    uint32_t selector,
    IOExternalMethodArguments *arguments,
    IOExternalMethodDispatch *dispatch,
    OSObject *target,
    void *reference)
{
    (void)dispatch;
    (void)target;
    (void)reference;

    if (!arguments || !m_allow_ro) {
        return kIOReturnNotPrivileged;
    }

    switch (selector) {
        case kOpenKRWSelectorGetInfo:    return doGetInfo(arguments);
        case kOpenKRWSelectorKRead:      return doKRead(arguments);
        case kOpenKRWSelectorKWrite:     return doKWrite(arguments);
        case kOpenKRWSelectorPhysRead:   return doPhysRead(arguments);
        case kOpenKRWSelectorPhysWrite:  return doPhysWrite(arguments);
        case kOpenKRWSelectorKVToPhys:   return doKVToPhys(arguments);
        case kOpenKRWSelectorWalkPT:     return doWalkPT(arguments);
        case kOpenKRWSelectorScan:       return doScan(arguments);
        case kOpenKRWSelectorWalkChain:  return doWalkChain(arguments);
        case kOpenKRWSelectorPACOp:      return doPACOp(arguments);
        case kOpenKRWSelectorReadSysReg: return doReadSysReg(arguments);
        case kOpenKRWSelectorKAlloc:     return doKAlloc(arguments);
        case kOpenKRWSelectorKFree:      return doKFree(arguments);
        case kOpenKRWSelectorBatch:      return doBatch(arguments);
        default:                         return kIOReturnUnsupported;
    }
}

IOReturn OpenKRWUserClient::doGetInfo(IOExternalMethodArguments *args) {
    if (!args->structureOutput || args->structureOutputSize < sizeof(openkrw_info_t)) {
        return kIOReturnBadArgument;
    }

    openkrw_info_t info;
    openkrw::zero_bytes(&info, sizeof(info));
    info.abi_version = OPENKRW_ABI_VERSION;
    info.page_size = openkrw::detect_page_size();
    info.arena_size = OPENKRW_DEFAULT_ARENA_SIZE;

    uint64_t tcr = 0;
    uint64_t ttbr1 = 0;
    openkrw_arch_read_sysreg(OPENKRW_SYSREG_TCR_EL1, &tcr);
    openkrw_arch_read_sysreg(OPENKRW_SYSREG_TTBR1_EL1, &ttbr1);
    info.tcr_el1 = tcr;
    info.ttbr1_el1 = ttbr1;

    int used_anchor = 0;
    openkrw_resolve_bases(
        info.page_size,
        &info.kernel_base,
        &info.kernel_slide,
        &info.kc_base,
        &info.kext_base,
        info.kernel_uuid,
        &used_anchor);

    uint64_t caps = OPENKRW_CAP_READ | OPENKRW_CAP_PHYS | OPENKRW_CAP_PAC |
                    OPENKRW_CAP_SYSREG | OPENKRW_CAP_ARENA;
    if (m_allow_rw) {
        caps |= OPENKRW_CAP_WRITE | OPENKRW_CAP_KCALL | OPENKRW_CAP_KALLOC;
    }
    if (used_anchor) {
        caps |= OPENKRW_CAP_ANCHOR;
    }
    info.capabilities = caps;

    openkrw::copy_bytes(args->structureOutput, &info, sizeof(info));
    args->structureOutputSize = sizeof(info);
    return kIOReturnSuccess;
}

IOReturn OpenKRWUserClient::doKRead(IOExternalMethodArguments *args) {
    if (args->scalarInputCount < 4U) {
        return kIOReturnBadArgument;
    }
    uint64_t kva = args->scalarInput[0];
    uint64_t len = args->scalarInput[1];
    uint64_t dst = args->scalarInput[2];
    uint32_t flags = static_cast<uint32_t>(args->scalarInput[3]);

    size_t got = 0;
    IOReturn kr = kIOReturnSuccess;

    if (flags & OPENKRW_FLAG_USE_ARENA) {
        kr = ensureArena();
        if (kr != kIOReturnSuccess) return kr;
        if (dst > m_arena_size || len > m_arena_size - dst) {
            return kIOReturnBadArgument;
        }
        kr = openkrw::kread_to_buf(kva, static_cast<uint8_t *>(m_arena_kva) + dst, static_cast<size_t>(len), flags, &got);
    } else if (args->structureOutput && args->structureOutputSize >= len && len <= OPENKRW_MAX_INLINE_IO) {
        kr = openkrw::kread_to_buf(kva, args->structureOutput, static_cast<size_t>(len), flags, &got);
        args->structureOutputSize = static_cast<uint32_t>(got);
    } else {
        kr = openkrw::kread_to_user(kva, dst, static_cast<size_t>(len), flags, &got);
    }

    if (args->scalarOutput && args->scalarOutputCount >= 1U) {
        args->scalarOutput[0] = got;
        args->scalarOutputCount = 1U;
    }
    return kr;
}

IOReturn OpenKRWUserClient::doKWrite(IOExternalMethodArguments *args) {
    if (!m_allow_rw) {
        return kIOReturnNotPrivileged;
    }
    if (args->scalarInputCount < 4U) {
        return kIOReturnBadArgument;
    }
    uint64_t kva = args->scalarInput[0];
    uint64_t len = args->scalarInput[1];
    uint64_t src = args->scalarInput[2];
    uint32_t flags = static_cast<uint32_t>(args->scalarInput[3]);

    size_t wrote = 0;
    IOReturn kr = kIOReturnSuccess;

    if (flags & OPENKRW_FLAG_USE_ARENA) {
        kr = ensureArena();
        if (kr != kIOReturnSuccess) return kr;
        if (src > m_arena_size || len > m_arena_size - src) {
            return kIOReturnBadArgument;
        }
        kr = openkrw::kwrite_from_buf(kva, static_cast<const uint8_t *>(m_arena_kva) + src, static_cast<size_t>(len), flags, &wrote);
    } else if (args->structureInput && args->structureInputSize >= len && len <= OPENKRW_MAX_INLINE_IO) {
        kr = openkrw::kwrite_from_buf(kva, args->structureInput, static_cast<size_t>(len), flags, &wrote);
    } else {
        kr = openkrw::kwrite_from_user(kva, src, static_cast<size_t>(len), flags, &wrote);
    }

    if (args->scalarOutput && args->scalarOutputCount >= 1U) {
        args->scalarOutput[0] = wrote;
        args->scalarOutputCount = 1U;
    }
    return kr;
}

IOReturn OpenKRWUserClient::doPhysRead(IOExternalMethodArguments *args) {
    if (args->scalarInputCount < 5U) {
        return kIOReturnBadArgument;
    }
    uint64_t pa = args->scalarInput[0];
    uint64_t len = args->scalarInput[1];
    uint64_t dst = args->scalarInput[2];
    uint32_t width = static_cast<uint32_t>(args->scalarInput[3]);
    uint32_t flags = static_cast<uint32_t>(args->scalarInput[4]);

    size_t got = 0;
    IOReturn kr = kIOReturnSuccess;

    if (flags & OPENKRW_FLAG_USE_ARENA) {
        kr = ensureArena();
        if (kr != kIOReturnSuccess) return kr;
        if (dst > m_arena_size || len > m_arena_size - dst) {
            return kIOReturnBadArgument;
        }
        kr = openkrw::phys_read_buf(pa, static_cast<uint8_t *>(m_arena_kva) + dst, static_cast<size_t>(len), width, flags, &got);
    } else if (args->structureOutput && args->structureOutputSize >= len && len <= OPENKRW_MAX_INLINE_IO) {
        kr = openkrw::phys_read_buf(pa, args->structureOutput, static_cast<size_t>(len), width, flags, &got);
        args->structureOutputSize = static_cast<uint32_t>(got);
    } else {
        uint8_t staging[1024];
        size_t done = 0;
        while (done < len) {
            size_t chunk = static_cast<size_t>(len - done);
            if (chunk > sizeof(staging)) chunk = sizeof(staging);
            if (width != 0U && chunk > width) {
                chunk = (chunk / width) * width;
            }
            size_t step_got = 0;
            kr = openkrw::phys_read_buf(pa + done, staging, chunk, width, flags, &step_got);
            if (step_got > 0) {
                if (copyout(staging, static_cast<user_addr_t>(dst + done), step_got) != 0) {
                    kr = kIOReturnVMError;
                    break;
                }
                done += step_got;
            }
            if (kr != kIOReturnSuccess) break;
        }
        got = done;
    }

    if (args->scalarOutput && args->scalarOutputCount >= 1U) {
        args->scalarOutput[0] = got;
        args->scalarOutputCount = 1U;
    }
    return kr;
}

IOReturn OpenKRWUserClient::doPhysWrite(IOExternalMethodArguments *args) {
    if (!m_allow_rw) {
        return kIOReturnNotPrivileged;
    }
    if (args->scalarInputCount < 5U) {
        return kIOReturnBadArgument;
    }
    uint64_t pa = args->scalarInput[0];
    uint64_t len = args->scalarInput[1];
    uint64_t src = args->scalarInput[2];
    uint32_t width = static_cast<uint32_t>(args->scalarInput[3]);
    uint32_t flags = static_cast<uint32_t>(args->scalarInput[4]);

    size_t wrote = 0;
    IOReturn kr = kIOReturnSuccess;

    if (flags & OPENKRW_FLAG_USE_ARENA) {
        kr = ensureArena();
        if (kr != kIOReturnSuccess) return kr;
        if (src > m_arena_size || len > m_arena_size - src) {
            return kIOReturnBadArgument;
        }
        kr = openkrw::phys_write_buf(pa, static_cast<const uint8_t *>(m_arena_kva) + src, static_cast<size_t>(len), width, flags, &wrote);
    } else if (args->structureInput && args->structureInputSize >= len && len <= OPENKRW_MAX_INLINE_IO) {
        kr = openkrw::phys_write_buf(pa, args->structureInput, static_cast<size_t>(len), width, flags, &wrote);
    } else {
        uint8_t staging[1024];
        size_t done = 0;
        while (done < len) {
            size_t chunk = static_cast<size_t>(len - done);
            if (chunk > sizeof(staging)) chunk = sizeof(staging);
            if (width != 0U && chunk > width) {
                chunk = (chunk / width) * width;
            }
            if (copyin(static_cast<user_addr_t>(src + done), staging, chunk) != 0) {
                kr = kIOReturnVMError;
                break;
            }
            size_t step_wrote = 0;
            kr = openkrw::phys_write_buf(pa + done, staging, chunk, width, flags, &step_wrote);
            done += step_wrote;
            if (kr != kIOReturnSuccess) break;
        }
        wrote = done;
    }

    if (args->scalarOutput && args->scalarOutputCount >= 1U) {
        args->scalarOutput[0] = wrote;
        args->scalarOutputCount = 1U;
    }
    return kr;
}

IOReturn OpenKRWUserClient::doKVToPhys(IOExternalMethodArguments *args) {
    if (args->scalarInputCount < 2U || !args->scalarOutput || args->scalarOutputCount < 3U) {
        return kIOReturnBadArgument;
    }
    uint64_t kva = args->scalarInput[0];
    uint64_t write_check = args->scalarInput[1];
    uint64_t par = write_check ? openkrw_arch_at_s1e1w(kva) : openkrw_arch_at_s1e1r(kva);
    int fault = openkrw_par_is_fault(par);

    args->scalarOutput[0] = fault ? 0ULL : openkrw_par_to_pa(par, kva);
    args->scalarOutput[1] = par;
    args->scalarOutput[2] = static_cast<uint64_t>(fault);
    args->scalarOutputCount = 3U;
    return kIOReturnSuccess;
}

IOReturn OpenKRWUserClient::doWalkPT(IOExternalMethodArguments *args) {
    if (args->scalarInputCount < 1U || !args->structureOutput ||
        args->structureOutputSize < sizeof(openkrw_ptwalk_t)) {
        return kIOReturnBadArgument;
    }
    openkrw_ptwalk_t walk;
    IOReturn kr = openkrw::walk_pt(args->scalarInput[0], &walk);
    if (kr != kIOReturnSuccess) {
        return kr;
    }
    openkrw::copy_bytes(args->structureOutput, &walk, sizeof(walk));
    args->structureOutputSize = sizeof(walk);
    return kIOReturnSuccess;
}

IOReturn OpenKRWUserClient::doScan(IOExternalMethodArguments *args) {
    if (!args->structureInput || args->structureInputSize < sizeof(openkrw_scan_req_t) ||
        !args->scalarOutput || args->scalarOutputCount < 3U) {
        return kIOReturnBadArgument;
    }
    IOReturn kr = ensureArena();
    if (kr != kIOReturnSuccess) {
        return kr;
    }
    openkrw_scan_req_t req;
    openkrw::copy_bytes(&req, args->structureInput, sizeof(req));

    uint64_t hits = 0;
    uint64_t scanned = 0;
    uint64_t skipped = 0;
    kr = openkrw::scan_memory(&req, m_arena_kva, static_cast<size_t>(m_arena_size), &hits, &scanned, &skipped);
    if (kr != kIOReturnSuccess) {
        return kr;
    }
    args->scalarOutput[0] = hits;
    args->scalarOutput[1] = scanned;
    args->scalarOutput[2] = skipped;
    args->scalarOutputCount = 3U;
    return kIOReturnSuccess;
}

IOReturn OpenKRWUserClient::doWalkChain(IOExternalMethodArguments *args) {
    if (!args->structureInput || args->structureInputSize < sizeof(openkrw_walk_req_t) ||
        !args->scalarOutput || args->scalarOutputCount < 3U) {
        return kIOReturnBadArgument;
    }
    IOReturn kr = ensureArena();
    if (kr != kIOReturnSuccess) {
        return kr;
    }
    openkrw_walk_req_t req;
    openkrw::copy_bytes(&req, args->structureInput, sizeof(req));

    uint64_t written = 0;
    uint64_t stop_reason = 0;
    uint64_t final_va = 0;
    kr = openkrw::walk_chain(&req, m_arena_kva, static_cast<size_t>(m_arena_size), &written, &stop_reason, &final_va);
    if (kr != kIOReturnSuccess) {
        return kr;
    }
    args->scalarOutput[0] = written;
    args->scalarOutput[1] = stop_reason;
    args->scalarOutput[2] = final_va;
    args->scalarOutputCount = 3U;
    return kIOReturnSuccess;
}

IOReturn OpenKRWUserClient::doPACOp(IOExternalMethodArguments *args) {
    if (args->scalarInputCount < 3U || !args->scalarOutput || args->scalarOutputCount < 2U) {
        return kIOReturnBadArgument;
    }
    uint32_t op = static_cast<uint32_t>(args->scalarInput[0]);
    uint64_t ptr = args->scalarInput[1];
    uint64_t ctx = args->scalarInput[2];
    uint64_t res = 0;
    uint64_t verified = 0;
    IOReturn kr = openkrw::pac_execute(op, ptr, ctx, m_allow_rw, &res, &verified);
    if (kr != kIOReturnSuccess) {
        return kr;
    }
    args->scalarOutput[0] = res;
    args->scalarOutput[1] = verified;
    args->scalarOutputCount = 2U;
    return kIOReturnSuccess;
}

IOReturn OpenKRWUserClient::doReadSysReg(IOExternalMethodArguments *args) {
    if (args->scalarInputCount < 1U || !args->scalarOutput || args->scalarOutputCount < 1U) {
        return kIOReturnBadArgument;
    }
    uint32_t reg_id = static_cast<uint32_t>(args->scalarInput[0]);
    uint64_t val = 0;
    if (openkrw_arch_read_sysreg(reg_id, &val) != 0) {
        return kIOReturnBadArgument;
    }
    args->scalarOutput[0] = val;
    args->scalarOutputCount = 1U;
    return kIOReturnSuccess;
}

IOReturn OpenKRWUserClient::allocBuffer(uint64_t size, uint32_t flags, openkrw_alloc_info_t *out_info) {
    if (!m_allow_rw) {
        return kIOReturnNotPrivileged;
    }
    if (!out_info || size == 0ULL || size > (16ULL * 1024ULL * 1024ULL)) {
        return kIOReturnBadArgument;
    }

    const uint32_t page_sz = openkrw::detect_page_size();
    IOOptionBits opts = kIOMemoryKernelUserShared | kIODirectionInOut;
    if (flags & OPENKRW_ALLOC_CONTIGUOUS) {
        opts |= kIOMemoryPhysicallyContiguous;
    }

    IOBufferMemoryDescriptor *buf = IOBufferMemoryDescriptor::inTaskWithOptions(
        kernel_task,
        opts,
        static_cast<vm_size_t>(size),
        page_sz);
    if (!buf) {
        return kIOReturnNoMemory;
    }

    void *kva_ptr = buf->getBytesNoCopy();
    if (!kva_ptr) {
        buf->release();
        return kIOReturnVMError;
    }
    openkrw::zero_bytes(kva_ptr, static_cast<size_t>(size));

    uint64_t kva = reinterpret_cast<uint64_t>(kva_ptr);
    uint64_t par = openkrw_arch_at_s1e1r(kva);
    uint64_t pa = openkrw_par_is_fault(par) ? 0ULL : openkrw_par_to_pa(par, kva);

    uint32_t handle = 0;
    bool stored = false;

    lockState();
    for (uint32_t i = 0; i < kMaxSessionAllocs; i++) {
        if (!m_allocs[i].in_use) {
            handle = m_next_handle++;
            if (m_next_handle == 0U) {
                m_next_handle = 1U;
            }
            m_allocs[i].desc = buf;
            m_allocs[i].kva = kva;
            m_allocs[i].pa = pa;
            m_allocs[i].size = size;
            m_allocs[i].flags = flags;
            m_allocs[i].handle = handle;
            m_allocs[i].in_use = true;
            stored = true;
            break;
        }
    }
    unlockState();

    if (!stored) {
        buf->release();
        return kIOReturnNoResources;
    }

    out_info->kva = kva;
    out_info->pa = pa;
    out_info->size = size;
    out_info->flags = flags;
    out_info->handle = handle;
    return kIOReturnSuccess;
}

IOReturn OpenKRWUserClient::freeBuffer(uint64_t kva_or_handle, bool by_handle) {
    if (!m_allow_rw) {
        return kIOReturnNotPrivileged;
    }

    IOBufferMemoryDescriptor *to_release = nullptr;
    lockState();
    for (uint32_t i = 0; i < kMaxSessionAllocs; i++) {
        if (!m_allocs[i].in_use) {
            continue;
        }
        bool match = by_handle
            ? (static_cast<uint64_t>(m_allocs[i].handle) == kva_or_handle)
            : (m_allocs[i].kva == kva_or_handle);
        if (match) {
            to_release = m_allocs[i].desc;
            m_allocs[i].desc = nullptr;
            m_allocs[i].kva = 0;
            m_allocs[i].pa = 0;
            m_allocs[i].size = 0;
            m_allocs[i].flags = 0;
            m_allocs[i].handle = 0;
            m_allocs[i].in_use = false;
            break;
        }
    }
    unlockState();

    if (to_release) {
        to_release->release();
        return kIOReturnSuccess;
    }

    if (m_provider && m_provider->releasePersistentAlloc(kva_or_handle, by_handle)) {
        return kIOReturnSuccess;
    }
    return kIOReturnNotFound;
}

IOReturn OpenKRWUserClient::doKAlloc(IOExternalMethodArguments *args) {
    if (args->scalarInputCount < 2U || !args->structureOutput ||
        args->structureOutputSize < sizeof(openkrw_alloc_info_t)) {
        return kIOReturnBadArgument;
    }
    openkrw_alloc_info_t info;
    openkrw::zero_bytes(&info, sizeof(info));
    IOReturn kr = allocBuffer(args->scalarInput[0], static_cast<uint32_t>(args->scalarInput[1]), &info);
    if (kr != kIOReturnSuccess) {
        return kr;
    }
    openkrw::copy_bytes(args->structureOutput, &info, sizeof(info));
    args->structureOutputSize = sizeof(info);
    return kIOReturnSuccess;
}

IOReturn OpenKRWUserClient::doKFree(IOExternalMethodArguments *args) {
    if (args->scalarInputCount < 2U) {
        return kIOReturnBadArgument;
    }
    return freeBuffer(args->scalarInput[0], args->scalarInput[1] != 0ULL);
}

IOReturn OpenKRWUserClient::executeBatchOp(openkrw_batch_op_t *op, void *arena_base, size_t arena_size) {
    op->status = kIOReturnSuccess;
    op->out0 = 0;
    op->out1 = 0;

    switch (op->op) {
        case OPENKRW_OP_NOP:
            return kIOReturnSuccess;

        case OPENKRW_OP_KREAD: {
            if (!arena_base || op->arena_offset > arena_size || op->size > arena_size - op->arena_offset) {
                op->status = kIOReturnBadArgument;
                return op->status;
            }
            size_t got = 0;
            op->status = openkrw::kread_to_buf(
                op->addr,
                static_cast<uint8_t *>(arena_base) + op->arena_offset,
                static_cast<size_t>(op->size),
                op->flags,
                &got);
            op->out0 = got;
            return op->status;
        }

        case OPENKRW_OP_KWRITE: {
            if (!m_allow_rw) {
                op->status = kIOReturnNotPrivileged;
                return op->status;
            }
            if (!arena_base || op->arena_offset > arena_size || op->size > arena_size - op->arena_offset) {
                op->status = kIOReturnBadArgument;
                return op->status;
            }
            size_t wrote = 0;
            op->status = openkrw::kwrite_from_buf(
                op->addr,
                static_cast<const uint8_t *>(arena_base) + op->arena_offset,
                static_cast<size_t>(op->size),
                op->flags,
                &wrote);
            op->out0 = wrote;
            return op->status;
        }

        case OPENKRW_OP_PHYS_READ: {
            if (!arena_base || op->arena_offset > arena_size || op->size > arena_size - op->arena_offset) {
                op->status = kIOReturnBadArgument;
                return op->status;
            }
            size_t got = 0;
            op->status = openkrw::phys_read_buf(
                op->addr,
                static_cast<uint8_t *>(arena_base) + op->arena_offset,
                static_cast<size_t>(op->size),
                op->aux,
                op->flags,
                &got);
            op->out0 = got;
            return op->status;
        }

        case OPENKRW_OP_PHYS_WRITE: {
            if (!m_allow_rw) {
                op->status = kIOReturnNotPrivileged;
                return op->status;
            }
            if (!arena_base || op->arena_offset > arena_size || op->size > arena_size - op->arena_offset) {
                op->status = kIOReturnBadArgument;
                return op->status;
            }
            size_t wrote = 0;
            op->status = openkrw::phys_write_buf(
                op->addr,
                static_cast<const uint8_t *>(arena_base) + op->arena_offset,
                static_cast<size_t>(op->size),
                op->aux,
                op->flags,
                &wrote);
            op->out0 = wrote;
            return op->status;
        }

        case OPENKRW_OP_KVTOPHYS: {
            uint64_t par = op->aux ? openkrw_arch_at_s1e1w(op->addr) : openkrw_arch_at_s1e1r(op->addr);
            int fault = openkrw_par_is_fault(par);
            op->out0 = fault ? 0ULL : openkrw_par_to_pa(par, op->addr);
            op->out1 = par;
            op->status = fault ? kIOReturnNotReadable : kIOReturnSuccess;
            return op->status;
        }

        case OPENKRW_OP_PAC: {
            op->status = openkrw::pac_execute(op->aux, op->addr, op->size, m_allow_rw, &op->out0, &op->out1);
            return op->status;
        }

        case OPENKRW_OP_SYSREG: {
            uint64_t val = 0;
            if (openkrw_arch_read_sysreg(op->aux, &val) != 0) {
                op->status = kIOReturnBadArgument;
                return op->status;
            }
            op->out0 = val;
            return kIOReturnSuccess;
        }

        case OPENKRW_OP_KALLOC: {
            openkrw_alloc_info_t info;
            openkrw::zero_bytes(&info, sizeof(info));
            op->status = allocBuffer(op->size, op->flags, &info);
            if (op->status == kIOReturnSuccess) {
                op->out0 = info.kva;
                op->out1 = info.pa;
                op->aux = info.handle;
            }
            return op->status;
        }

        case OPENKRW_OP_KFREE: {
            op->status = freeBuffer(op->addr, op->aux != 0U);
            return op->status;
        }

        case OPENKRW_OP_KCALL: {
            if (!m_allow_rw) {
                op->status = kIOReturnNotPrivileged;
                return op->status;
            }
            op->status = openkrw::kcall_execute(op->addr, op->args, op->size, op->aux, &op->out0, &op->out1);
            return op->status;
        }

        default:
            op->status = kIOReturnUnsupported;
            return op->status;
    }
}

IOReturn OpenKRWUserClient::doBatch(IOExternalMethodArguments *args) {
    uint32_t completed = 0;

    /* Inline struct mode: allows Batch/KCall without requiring Arena mapping. */
    if (args->scalarInputCount == 0U && args->structureInput && args->structureOutput) {
        if (args->structureInputSize == 0U ||
            (args->structureInputSize % sizeof(openkrw_batch_op_t)) != 0U ||
            args->structureOutputSize < args->structureInputSize) {
            return kIOReturnBadArgument;
        }
        uint32_t count = static_cast<uint32_t>(args->structureInputSize / sizeof(openkrw_batch_op_t));
        if (count > (OPENKRW_MAX_INLINE_IO / sizeof(openkrw_batch_op_t))) {
            return kIOReturnBadArgument;
        }
        openkrw_batch_op_t *out_ops = static_cast<openkrw_batch_op_t *>(args->structureOutput);
        openkrw::copy_bytes(out_ops, args->structureInput, args->structureInputSize);
        for (uint32_t i = 0; i < count; i++) {
            executeBatchOp(&out_ops[i], m_arena_kva, static_cast<size_t>(m_arena_size));
            completed++;
        }
        args->structureOutputSize = args->structureInputSize;
        if (args->scalarOutput && args->scalarOutputCount >= 1U) {
            args->scalarOutput[0] = completed;
            args->scalarOutputCount = 1U;
        }
        return kIOReturnSuccess;
    }

    /* Arena mode: ops array lives inside shared Arena at arena_offset. */
    if (args->scalarInputCount < 3U) {
        return kIOReturnBadArgument;
    }
    IOReturn kr = ensureArena();
    if (kr != kIOReturnSuccess) {
        return kr;
    }

    uint64_t ops_off = args->scalarInput[0];
    uint64_t op_count = args->scalarInput[1];
    uint32_t batch_flags = static_cast<uint32_t>(args->scalarInput[2]);

    if (op_count == 0ULL || op_count > OPENKRW_MAX_BATCH_OPS) {
        return kIOReturnBadArgument;
    }
    uint64_t ops_bytes = op_count * sizeof(openkrw_batch_op_t);
    if (ops_off > m_arena_size || ops_bytes > m_arena_size - ops_off) {
        return kIOReturnBadArgument;
    }

    openkrw_batch_op_t *ops = reinterpret_cast<openkrw_batch_op_t *>(
        static_cast<uint8_t *>(m_arena_kva) + ops_off);

    for (uint64_t i = 0; i < op_count; i++) {
        IOReturn op_kr = executeBatchOp(&ops[i], m_arena_kva, static_cast<size_t>(m_arena_size));
        completed++;
        if (op_kr != kIOReturnSuccess && (batch_flags & OPENKRW_BATCH_STOP_ON_ERROR)) {
            break;
        }
    }

    if (args->scalarOutput && args->scalarOutputCount >= 1U) {
        args->scalarOutput[0] = completed;
        args->scalarOutputCount = 1U;
    }
    return kIOReturnSuccess;
}
