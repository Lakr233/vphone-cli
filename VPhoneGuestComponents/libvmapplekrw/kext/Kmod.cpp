/* SPDX-License-Identifier: MIT */
#include <mach/mach_types.h>
#include <mach/kmod.h>

extern "C" {

extern kern_return_t _start(kmod_info_t *ki, void *data);
extern kern_return_t _stop(kmod_info_t *ki, void *data);

__attribute__((visibility("default"), aligned(8)))
KMOD_EXPLICIT_DECL(dev.owngoal.libvmapplekrw, "2.0.0", _start, _stop)

__attribute__((visibility("default")))
kmod_start_func_t *_realmain = nullptr;

__attribute__((visibility("default")))
kmod_stop_func_t *_antimain = nullptr;

__attribute__((visibility("default")))
int _kext_apple_cc = __APPLE_CC__;

/*
 * On modern XNU (arm64e iOS / macOS), OSKext::start() invokes
 * OSMetaClass::preModLoad(), runs __DATA_CONST,__mod_init_func constructors,
 * and invokes OSMetaClass::postModLoad() before calling kmod_info.start().
 * Providing _start/_stop directly removes any dependency on macOS-tagged
 * libkmod.a / libkmodc++.a archives while preserving full kmod_info ABI.
 */
__attribute__((visibility("default")))
kern_return_t _start(kmod_info_t *ki, void *data) {
    if (_realmain != nullptr) {
        return _realmain(ki, data);
    }
    return KERN_SUCCESS;
}

__attribute__((visibility("default")))
kern_return_t _stop(kmod_info_t *ki, void *data) {
    if (_antimain != nullptr) {
        return _antimain(ki, data);
    }
    return KERN_SUCCESS;
}

__attribute__((visibility("default")))
const char *OSKextGetCurrentIdentifier(void) {
    return kmod_info.name;
}

__attribute__((visibility("default")))
const char *OSKextGetCurrentVersionString(void) {
    return kmod_info.version;
}

__attribute__((visibility("default")))
uint32_t OSKextGetCurrentLoadTag(void) {
    return static_cast<uint32_t>(kmod_info.id);
}

} /* extern "C" */
