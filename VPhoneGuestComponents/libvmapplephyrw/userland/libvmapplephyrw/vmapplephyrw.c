/* SPDX-License-Identifier: MIT */
#include <vmapplephyrw/vmapplephyrw.h>
#include <vmapplephyrw/vmapplephyrw_host.h>
#include "arch.h"

#include <errno.h>
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdatomic.h>
#include <string.h>

static pthread_mutex_t g_probe_mu = PTHREAD_MUTEX_INITIALIZER;
static _Atomic int g_state = 0; /* 0 = unknown, 1 = available, -1 = unavailable */
static _Thread_local volatile sig_atomic_t g_probing = 0;
static _Thread_local sigjmp_buf g_probe_jmp;
static struct sigaction g_prev_sigill;

static void probe_sigill_handler(int sig, siginfo_t *info, void *uap) {
    if (g_probing) {
        g_probing = 0;
        siglongjmp(g_probe_jmp, 1);
    }
    struct sigaction prev = g_prev_sigill;
    if ((prev.sa_flags & SA_SIGINFO) != 0 && prev.sa_sigaction != NULL) {
        prev.sa_sigaction(sig, info, uap);
        return;
    }
    if (prev.sa_handler != SIG_DFL && prev.sa_handler != SIG_IGN && prev.sa_handler != NULL) {
        prev.sa_handler(sig);
        return;
    }
    signal(sig, SIG_DFL);
    raise(sig);
}

static int host_rc_to_errno(int64_t rc) {
    switch (rc) {
        case VMAPPLEPHYRW_HOST_DONE:        return 0;
        case VMAPPLEPHYRW_HOST_BAD_ACCESS:  return EINVAL;
        case VMAPPLEPHYRW_HOST_NOTHING:     return EFAULT;
        case VMAPPLEPHYRW_HOST_UNSUPPORTED: return ENOTSUP;
        default:                            return EIO;
    }
}

static int64_t safe_host_call(uint64_t function, uint64_t arg1, uint64_t arg2,
                              uint64_t arg3, uint64_t *out_value,
                              int *out_trapped) {
    volatile int64_t rc = VMAPPLEPHYRW_HOST_UNSUPPORTED;
    volatile int trapped = 1;
    uint64_t value = 0;
    struct sigaction sa;

    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = probe_sigill_handler;
    sa.sa_flags = SA_SIGINFO;
    sigemptyset(&sa.sa_mask);

    pthread_mutex_lock(&g_probe_mu);
    if (sigaction(SIGILL, &sa, &g_prev_sigill) == 0) {
        if (sigsetjmp(g_probe_jmp, 1) == 0) {
            g_probing = 1;
            rc = vmapplephyrw_host_call(function, arg1, arg2, arg3, &value);
            g_probing = 0;
            trapped = 0;
        } else {
            g_probing = 0;
            trapped = 1;
        }
        (void)sigaction(SIGILL, &g_prev_sigill, NULL);
    }
    pthread_mutex_unlock(&g_probe_mu);

    if (out_trapped) {
        *out_trapped = trapped;
    }
    if (!trapped && out_value) {
        *out_value = value;
    }
    return rc;
}

int vmapplephyrw_probe(void) {
    int trapped = 1;
    int64_t rc = safe_host_call(VMAPPLEPHYRW_HOST_PHYS_READ, 0ULL, 0ULL, 0ULL,
                                NULL, &trapped);
    int available = (!trapped && rc == VMAPPLEPHYRW_HOST_BAD_ACCESS);
    atomic_store_explicit(&g_state, available ? 1 : -1, memory_order_release);
    return available ? 0 : ENOTSUP;
}

static int ensure_available(void) {
    int st = atomic_load_explicit(&g_state, memory_order_acquire);
    if (st > 0) {
        return 0;
    }
    if (st < 0) {
        return ENOTSUP;
    }
    return vmapplephyrw_probe();
}

static int query_info_key(uint64_t key, uint64_t *out_value) {
    uint64_t value = 0;
    int64_t rc = vmapplephyrw_host_call(VMAPPLEPHYRW_HOST_PHYS_INFO, key, 0ULL,
                                        0ULL, &value);
    if (rc == VMAPPLEPHYRW_HOST_DONE) {
        *out_value = value;
        return 1;
    }
    if (rc == VMAPPLEPHYRW_HOST_UNSUPPORTED) {
        return -1;
    }
    return 0;
}

int vmapplephyrw_get_info(vmapplephyrw_info_t *out_info) {
    if (!out_info) {
        return EINVAL;
    }
    memset(out_info, 0, sizeof(*out_info));

    int err = ensure_available();
    if (err != 0) {
        return err;
    }

    /* Probe INFO support with SIGILL protection for older hosts without INFO. */
    uint64_t value = 0;
    int trapped = 1;
    int64_t rc = safe_host_call(VMAPPLEPHYRW_HOST_PHYS_INFO,
                                VMAPPLEPHYRW_HOST_INFO_ABI_VERSION, 0ULL, 0ULL,
                                &value, &trapped);
    if (trapped || rc != VMAPPLEPHYRW_HOST_DONE || value == 0ULL) {
        return ENOTSUP;
    }
    out_info->abi_version = (uint32_t)value;

    int st = 0;
    if ((st = query_info_key(VMAPPLEPHYRW_HOST_INFO_PAGE_SIZE, &value)) > 0) {
        out_info->page_size = (uint32_t)value;
    } else if (st < 0) {
        goto unsupported;
    }
    if ((st = query_info_key(VMAPPLEPHYRW_HOST_INFO_KERNEL_SLIDE, &value)) > 0) {
        out_info->kernel_slide = value;
    } else if (st < 0) {
        goto unsupported;
    }
    if ((st = query_info_key(VMAPPLEPHYRW_HOST_INFO_KERNEL_BASE, &value)) > 0) {
        out_info->kernel_base = value;
    } else if (st < 0) {
        goto unsupported;
    }
    if ((st = query_info_key(VMAPPLEPHYRW_HOST_INFO_KC_BASE, &value)) > 0) {
        out_info->kc_base = value;
    } else if (st < 0) {
        goto unsupported;
    }
    if ((st = query_info_key(VMAPPLEPHYRW_HOST_INFO_KERNEL_PA, &value)) > 0) {
        out_info->kernel_pa = value;
    } else if (st < 0) {
        goto unsupported;
    }
    if ((st = query_info_key(VMAPPLEPHYRW_HOST_INFO_KC_PA, &value)) > 0) {
        out_info->kc_pa = value;
    } else if (st < 0) {
        goto unsupported;
    }
    if ((st = query_info_key(VMAPPLEPHYRW_HOST_INFO_TTBR1_EL1, &value)) > 0) {
        out_info->ttbr1_el1 = value;
    } else if (st < 0) {
        goto unsupported;
    }
    if ((st = query_info_key(VMAPPLEPHYRW_HOST_INFO_TCR_EL1, &value)) > 0) {
        out_info->tcr_el1 = value;
    } else if (st < 0) {
        goto unsupported;
    }
    if ((st = query_info_key(VMAPPLEPHYRW_HOST_INFO_MAIR_EL1, &value)) > 0) {
        out_info->mair_el1 = value;
    } else if (st < 0) {
        goto unsupported;
    }
    if ((st = query_info_key(VMAPPLEPHYRW_HOST_INFO_DRAM_BASE, &value)) > 0) {
        out_info->dram_base = value;
    } else if (st < 0) {
        goto unsupported;
    }
    if ((st = query_info_key(VMAPPLEPHYRW_HOST_INFO_DRAM_SIZE, &value)) > 0) {
        out_info->dram_size = value;
    } else if (st < 0) {
        goto unsupported;
    }

    uint64_t uuid_lo = 0, uuid_hi = 0;
    int st_lo = query_info_key(VMAPPLEPHYRW_HOST_INFO_KERNEL_UUID_LO, &uuid_lo);
    if (st_lo < 0) {
        goto unsupported;
    }
    int st_hi = query_info_key(VMAPPLEPHYRW_HOST_INFO_KERNEL_UUID_HI, &uuid_hi);
    if (st_hi < 0) {
        goto unsupported;
    }
    if (st_lo > 0 && st_hi > 0) {
        for (size_t i = 0; i < 8; i++) {
            out_info->kernel_uuid[i] = (uint8_t)(uuid_lo >> (i * 8U));
            out_info->kernel_uuid[8 + i] = (uint8_t)(uuid_hi >> (i * 8U));
        }
    }
    return 0;

unsupported:
    memset(out_info, 0, sizeof(*out_info));
    return ENOTSUP;
}

static int valid_width(uint64_t pa, uint32_t size) {
    if (size != 1U && size != 2U && size != 4U && size != 8U) {
        return 0;
    }
    return (pa & (uint64_t)(size - 1U)) == 0ULL;
}

int vmapplephyrw_phys_load(uint64_t pa, uint32_t size, uint64_t *out_value) {
    if (!out_value) {
        return EINVAL;
    }
    int err = ensure_available();
    if (err != 0) {
        return err;
    }
    if (!valid_width(pa, size)) {
        return EINVAL;
    }
    uint64_t value = 0;
    int64_t rc = vmapplephyrw_host_call(VMAPPLEPHYRW_HOST_PHYS_READ, pa, size, 0ULL, &value);
    err = host_rc_to_errno(rc);
    if (err == 0) {
        *out_value = (size < 8U) ? (value & ((1ULL << (size * 8U)) - 1ULL)) : value;
    }
    return err;
}

int vmapplephyrw_phys_store(uint64_t pa, uint32_t size, uint64_t value) {
    int err = ensure_available();
    if (err != 0) {
        return err;
    }
    if (!valid_width(pa, size)) {
        return EINVAL;
    }
    return host_rc_to_errno(vmapplephyrw_host_call(VMAPPLEPHYRW_HOST_PHYS_WRITE, pa, size, value, NULL));
}

int pr64(uint64_t pa, uint64_t *out_value) {
    return vmapplephyrw_phys_load(pa, 8U, out_value);
}

int pw64(uint64_t pa, uint64_t value) {
    return vmapplephyrw_phys_store(pa, 8U, value);
}

int pr32(uint64_t pa, uint32_t *out_value) {
    if (!out_value) {
        return EINVAL;
    }
    uint64_t value = 0;
    int err = vmapplephyrw_phys_load(pa, 4U, &value);
    if (err == 0) {
        *out_value = (uint32_t)value;
    }
    return err;
}

int pw32(uint64_t pa, uint32_t value) {
    return vmapplephyrw_phys_store(pa, 4U, (uint64_t)value);
}

/* 0 if `granule` cannot be used for this range. */
static uint32_t phys_part(uint64_t pa, size_t len, uint32_t granule) {
    uint32_t part = granule ? granule : 8U;
    if (part > 8U || (part & (part - 1U)) != 0U) {
        return 0;
    }
    while (part > len || (pa & (uint64_t)(part - 1U)) != 0ULL) {
        if (granule) {
            return 0;
        }
        part /= 2U;
    }
    return part;
}

static int validate_range(uint64_t pa, const void *buf, size_t len, uint32_t granule) {
    if (len > 0 && !buf) {
        return EINVAL;
    }
    if (granule != 0U && granule != 1U && granule != 2U && granule != 4U && granule != 8U) {
        return EINVAL;
    }
    if (granule != 0U && ((pa & (uint64_t)(granule - 1U)) != 0ULL || (len % granule) != 0U)) {
        return EINVAL;
    }
    if (len > 0 && pa > UINT64_MAX - (uint64_t)(len - 1U)) {
        return EFAULT;
    }
    return 0;
}

int vmapplephyrw_physread(uint64_t pa, void *buf, size_t len, uint32_t granule) {
    int err = validate_range(pa, buf, len, granule);
    if (err != 0) {
        return err;
    }
    if (len == 0) {
        return ensure_available();
    }
    uint8_t *out = (uint8_t *)buf;
    while (len > 0) {
        uint32_t part = phys_part(pa, len, granule);
        uint64_t word = 0;
        err = part ? vmapplephyrw_phys_load(pa, part, &word) : EINVAL;
        if (err != 0) {
            return err;
        }
        memcpy(out, &word, part);
        out += part;
        pa += part;
        len -= part;
    }
    return 0;
}

int vmapplephyrw_physwrite(uint64_t pa, const void *buf, size_t len, uint32_t granule) {
    int err = validate_range(pa, buf, len, granule);
    if (err != 0) {
        return err;
    }
    if (len == 0) {
        return ensure_available();
    }
    const uint8_t *in = (const uint8_t *)buf;
    while (len > 0) {
        uint32_t part = phys_part(pa, len, granule);
        uint64_t word = 0;
        if (part) {
            memcpy(&word, in, part);
        }
        err = part ? vmapplephyrw_phys_store(pa, part, word) : EINVAL;
        if (err != 0) {
            return err;
        }
        in += part;
        pa += part;
        len -= part;
    }
    return 0;
}
