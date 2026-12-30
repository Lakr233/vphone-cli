/* SPDX-License-Identifier: MIT */
#include "UserClient.h"
#include "Arch.h"

#include <libkern/c++/OSBoolean.h>
#include <vmapplekrw/vmapplekrw_abi.h>
#include <vmapplekrw/vmapplekrw_core.h>

extern "C" void vmapplekrw_resolve_bases(vmapplekrw_info_t *info);

#define super IOUserClient
OSDefineMetaClassAndStructors(VMAppleKRWUserClient, IOUserClient)

static bool is_entitled(task_t task) {
    OSObject *value = IOUserClient::copyClientEntitlement(task, VMAPPLEKRW_ENTITLEMENT);
    if (!value) {
        return false;
    }
    bool allowed = value->getMetaClass() == &OSBoolean::gMetaClass && static_cast<OSBoolean *>(value)->isTrue();
    value->release();
    return allowed;
}

static uint32_t translate_normal(void *ctx, uint64_t va, uint64_t *out_pa) {
    uint64_t par = vmapplekrw_arch_at_s1e1r(va);
    if (vmapplekrw_par_is_fault(par) || vmapplekrw_par_is_device(par)) {
        return vmapplekrw_par_hole_shift(par, *static_cast<const uint32_t *>(ctx));
    }
    *out_pa = vmapplekrw_par_to_pa(par, va);
    return 0;
}

static uint64_t sign(uint64_t address, uint32_t key, uint64_t context) {
    switch (key) {
        case VMAPPLEKRW_PAC_IA: return vmapplekrw_arch_pacia(address, context);
        case VMAPPLEKRW_PAC_IB: return vmapplekrw_arch_pacib(address, context);
        case VMAPPLEKRW_PAC_DA: return vmapplekrw_arch_pacda(address, context);
        case VMAPPLEKRW_PAC_DB: return vmapplekrw_arch_pacdb(address, context);
        default:                return address;
    }
}

static IOReturn get_info(IOExternalMethodArguments *args) {
    if (args->scalarInputCount != 2U || args->scalarInput[0] > VMAPPLEKRW_PAC_DB ||
        !args->structureOutput || args->structureOutputSize < sizeof(vmapplekrw_info_t)) {
        return kIOReturnBadArgument;
    }
    vmapplekrw_info_t *info = static_cast<vmapplekrw_info_t *>(args->structureOutput);
    vmapplekrw_core_memzero(info, sizeof(*info));
    info->abi_version = VMAPPLEKRW_ABI_VERSION;
    info->tcr_el1 = vmapplekrw_arch_tcr_el1();
    info->ttbr1_el1 = vmapplekrw_arch_ttbr1_el1();
    info->mair_el1 = vmapplekrw_arch_mair_el1();
    info->page_size = 1U << vmapplekrw_tcr_tg1_page_shift(info->tcr_el1);
    vmapplekrw_resolve_bases(info);
    uint32_t page_bits = vmapplekrw_tcr_tg1_page_shift(info->tcr_el1);
    info->linear_count = vmapplekrw_linear_build(
        info->linear, info->tcr_el1, info->ttbr1_el1, info->kext_base, translate_normal, &page_bits);
    info->pac_key = static_cast<uint32_t>(args->scalarInput[0]);
    info->pac_context = args->scalarInput[1];
    info->kernel_base = sign(info->kernel_base, info->pac_key, info->pac_context);
    info->kc_base = sign(info->kc_base, info->pac_key, info->pac_context);
    info->kext_base = sign(info->kext_base, info->pac_key, info->pac_context);
    args->structureOutputSize = sizeof(*info);
    return kIOReturnSuccess;
}

bool VMAppleKRWUserClient::initWithTask(task_t owningTask, void *securityID, UInt32 type, OSDictionary *properties) {
    return super::initWithTask(owningTask, securityID, type, properties) && owningTask && is_entitled(owningTask);
}

IOReturn VMAppleKRWUserClient::clientClose() {
    terminate();
    return kIOReturnSuccess;
}

IOReturn VMAppleKRWUserClient::externalMethod(
    uint32_t selector,
    IOExternalMethodArguments *args,
    IOExternalMethodDispatch *,
    OSObject *,
    void *)
{
    if (!args) {
        return kIOReturnBadArgument;
    }
    switch (selector) {
        case kVMAppleKRWSelectorGetInfo:
            return get_info(args);
        case kVMAppleKRWSelectorKR64:
            if (args->scalarInputCount != 1U || !args->scalarOutput || args->scalarOutputCount < 1U) {
                return kIOReturnBadArgument;
            }
            args->scalarOutput[0] = vmapplekrw_kr64(args->scalarInput[0]);
            args->scalarOutputCount = 1U;
            return kIOReturnSuccess;
        case kVMAppleKRWSelectorKW64:
            if (args->scalarInputCount != 2U) {
                return kIOReturnBadArgument;
            }
            vmapplekrw_kw64(args->scalarInput[0], args->scalarInput[1]);
            return kIOReturnSuccess;
        default:
            return kIOReturnUnsupported;
    }
}
