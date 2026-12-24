/*
 * vphone_hv_bench.m — Cross-Silicon Host Microbenchmark & Firmware Matrix Runner
 *
 * Pure Objective-C / C11 / Metal / Hypervisor.framework (zero Python).
 * Carries only com.apple.security.hypervisor = true (SIP fully enabled).
 *
 * Modes:
 *   vphone-bench --micro [--json <out.json>]
 *   vphone-bench --matrix <fw-matrix-dir> [--hv <vphone-hv>] [--wd <sec>]
 *                [--smp <n>] [--filter <substr>] [--json <out.json>] [--md <out.md>]
 */

#import <Foundation/Foundation.h>
#import <Hypervisor/Hypervisor.h>
#import <Metal/Metal.h>

#include "vphone_hv.h"
#include "vphone_hv_main_internal.h"
#include "vphone_hv_qos.h"
#include "vphone_hv_snap.h"
#include "vphone_hv_xlat.h"

#include <fcntl.h>
#include <libkern/OSCacheControl.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/sysctl.h>
#include <unistd.h>

/* ==================== Timebase & Host Info Helpers ==================== */

static double ticks_to_ns(uint64_t ticks) {
    static mach_timebase_info_data_t tb = {0, 0};
    if (tb.denom == 0U) {
        if (mach_timebase_info(&tb) != KERN_SUCCESS || tb.denom == 0U) {
            tb.numer = 125U;
            tb.denom = 3U;
        }
    }
    return (double)ticks * (double)tb.numer / (double)tb.denom;
}

static NSString *sysctl_string(const char *name) {
    size_t len = 0;
    if (sysctlbyname(name, NULL, &len, NULL, 0) != 0 || len == 0) return @"unknown";
    char *buf = calloc(1, len + 1);
    if (!buf) return @"unknown";
    NSString *res = @"unknown";
    if (sysctlbyname(name, buf, &len, NULL, 0) == 0) {
        res = [NSString stringWithUTF8String:buf] ?: @"unknown";
    }
    free(buf);
    return res;
}

static uint64_t sysctl_u64(const char *name) {
    uint64_t v = 0;
    size_t sz = sizeof(v);
    if (sysctlbyname(name, &v, &sz, NULL, 0) == 0) return v;
    uint32_t v32 = 0;
    sz = sizeof(v32);
    if (sysctlbyname(name, &v32, &sz, NULL, 0) == 0) return (uint64_t)v32;
    return 0ULL;
}

static NSString *query_sip_status(void) {
    FILE *fp = popen("/usr/bin/csrutil status 2>&1", "r");
    if (!fp) return @"unknown";
    char buf[256] = {0};
    size_t n = fread(buf, 1, sizeof(buf) - 1, fp);
    pclose(fp);
    buf[n] = '\0';
    NSString *s = [[NSString stringWithUTF8String:buf]
        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return s.length ? s : @"unknown";
}

/* ==================== Hypervisor & Translator Microbenchmarks ==================== */

typedef struct {
    bool     hv_ok;
    bool     dbg45, csv2_2, amair, afsr0, afsr1, mdccint, scxtnum0, scxtnum1, host_tlbi;
    double   hvc_ns;
    double   hvc_mops;
    double   protect_ns;
    double   host_tlbi_ns;
    double   xlat_x1_gibs;
    double   xlat_x1_mins;
    double   xlat_gfni_mops;
    double   xlat_gfni_ns;
    double   shadow_sync_mptes;
    double   shadow_dirty_mptes;
    double   shadow_va_ns;
    double   snap_ram_read_gibs;
    uint64_t xlat_sink;
} hv_micro_result_t;

typedef struct {
    double   peak_1c_ghz;
    double   super_ghz;
    double   perf_ghz;
    double   eff_ghz;
    uint32_t n_super;
    uint32_t n_perf;
    uint32_t n_eff;
} spe_tier_micro_result_t;

typedef struct {
    int id;
    int tier; /* 0=S, 1=P, 2=E */
    qos_class_t qc;
    int rel;
    double ghz;
    atomic_int *ready;
    atomic_int *go;
} spe_worker_arg_t;

static void dvfs_warmup_ms(double ms) {
    uint64_t w0 = mach_absolute_time();
    uint64_t x = 1ULL;
    while (ticks_to_ns(mach_absolute_time() - w0) < ms * 1e6) {
        for (int i = 0; i < 4096; i++) {
            __asm__ volatile("add %0, %0, #1\n\tadd %0, %0, #3\n\t" : "+r"(x));
        }
    }
    if (x == 0xdeadbeefcafeULL) putchar('!');
}

static double measure_add_chain_ghz(uint64_t iters) {
    uint64_t x = 1ULL;
    uint64_t t0 = mach_absolute_time();
    for (uint64_t i = 0; i < iters; i++) {
        __asm__ volatile(
            "add %0, %0, #1\n\t"
            "add %0, %0, #3\n\t"
            "add %0, %0, #5\n\t"
            "add %0, %0, #7\n\t"
            : "+r"(x)
        );
    }
    uint64_t t1 = mach_absolute_time();
    if (x == 0xdeadbeefcafeULL) putchar('!');
    double ns = ticks_to_ns(t1 - t0);
    return (ns > 0.0) ? ((double)(iters * 4ULL) / ns) : 0.0;
}

static void *spe_tier_worker(void *arg) {
    spe_worker_arg_t *a = (spe_worker_arg_t *)arg;
    (void)pthread_set_qos_class_self_np(a->qc, a->rel);
    atomic_fetch_add_explicit(a->ready, 1, memory_order_release);
    while (!atomic_load_explicit(a->go, memory_order_acquire)) {
        __asm__ volatile("yield");
    }
    dvfs_warmup_ms(20.0);
    a->ghz = measure_add_chain_ghz(40000000ULL);
    return NULL;
}

static spe_tier_micro_result_t run_spe_tier_micro(void) {
    spe_tier_micro_result_t out;
    memset(&out, 0, sizeof(out));
    vphone_hv_qos_topology_t topo = vphone_hv_qos_get_topology();
    out.n_super = topo.n_super;
    out.n_perf  = topo.n_perf;
    out.n_eff   = topo.n_eff;

    /* 1-thread peak turbo on primary S/P core */
    (void)pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    dvfs_warmup_ms(20.0);
    out.peak_1c_ghz = measure_add_chain_ghz(40000000ULL);

    /* Full-chip concurrent S/P/E tier separation probe */
    uint32_t n = topo.n_super + topo.n_perf + topo.n_eff;
    if (n == 0U || n > 128U) return out;
    spe_worker_arg_t *args = calloc(n, sizeof(*args));
    pthread_t *ths = calloc(n, sizeof(*ths));
    if (!args || !ths) { free(args); free(ths); return out; }
    atomic_int ready = 0, go = 0;
    for (uint32_t i = 0; i < n; i++) {
        args[i].id = (int)i;
        args[i].ready = &ready;
        args[i].go = &go;
        if (i < topo.n_super) {
            args[i].tier = 0;
            args[i].qc = QOS_CLASS_USER_INTERACTIVE;
            args[i].rel = 0;
        } else if (i < topo.n_super + topo.n_perf) {
            args[i].tier = 1;
            args[i].qc = (topo.n_super > 0U) ? QOS_CLASS_USER_INITIATED : QOS_CLASS_USER_INTERACTIVE;
            args[i].rel = 0;
        } else {
            args[i].tier = 2;
            args[i].qc = QOS_CLASS_UTILITY;
            args[i].rel = 0;
        }
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        (void)pthread_attr_set_qos_class_np(&attr, args[i].qc, args[i].rel);
        pthread_create(&ths[i], &attr, spe_tier_worker, &args[i]);
        pthread_attr_destroy(&attr);
    }
    while ((uint32_t)atomic_load_explicit(&ready, memory_order_acquire) < n) {
        __asm__ volatile("yield");
    }
    atomic_store_explicit(&go, 1, memory_order_release);
    double sum_s = 0.0, sum_p = 0.0, sum_e = 0.0;
    uint32_t cs = 0, cp = 0, ce = 0;
    for (uint32_t i = 0; i < n; i++) {
        pthread_join(ths[i], NULL);
        if (args[i].tier == 0) { sum_s += args[i].ghz; cs++; }
        else if (args[i].tier == 1) { sum_p += args[i].ghz; cp++; }
        else { sum_e += args[i].ghz; ce++; }
    }
    if (cs) out.super_ghz = sum_s / (double)cs;
    if (cp) out.perf_ghz  = sum_p / (double)cp;
    if (ce) out.eff_ghz   = sum_e / (double)ce;
    free(args);
    free(ths);
    return out;
}

static hv_micro_result_t run_hv_micro_body(void) {
    hv_micro_result_t r;
    memset(&r, 0, sizeof(r));
    (void)pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    dvfs_warmup_ms(20.0);

    /* 1. Multi-ISA Static Translator (ARM64E_X1 + SPRR) throughput */
    {
        const size_t nwords = VPHONE_PAGE_SZ / 4U;
        uint32_t *src = aligned_alloc(VPHONE_PAGE_SZ, VPHONE_PAGE_SZ);
        uint32_t *dst = aligned_alloc(VPHONE_PAGE_SZ, VPHONE_PAGE_SZ);
        if (src && dst) {
            static const uint32_t pattern[8] = {
                0xd503253fU, /* PACIASPPC */
                0xd503237fU, /* PACIBSP */
                0xd53ef1a0U, /* MRS X0, SPRR_PERM_EL0 */
                0x9ac12000U, /* ADDPT X0, X0, X1 */
                0xda812021U, /* SUBPT X1, X1, X1 */
                0xdac12442U, /* MADDPT X2, X2, X1, X9 */
                0xdac10420U, /* AUTIASPPCr X1 */
                0xd65f03c0U, /* RET */
            };
            for (size_t i = 0; i < nwords; i++) src[i] = pattern[i & 7U];
            const int iters = 4096; /* 64 MiB */
            uint64_t sink = 0;
            uint64_t t0 = mach_absolute_time();
            for (int it = 0; it < iters; it++) {
                sink += vphone_xlat_lower_x1_page(src, dst, nwords, (uint32_t)(it & 7), true);
            }
            uint64_t t1 = mach_absolute_time();
            double sec = ticks_to_ns(t1 - t0) / 1e9;
            double bytes = (double)iters * (double)VPHONE_PAGE_SZ;
            double insns = (double)iters * (double)nwords;
            r.xlat_x1_gibs = (bytes / (1024.0 * 1024.0 * 1024.0)) / sec;
            r.xlat_x1_mins = (insns / 1e6) / sec;
            r.xlat_sink ^= sink ^ dst[0];
        }
        free(src);
        free(dst);
    }

    /* 2. Apple GFNI SIMD emulator throughput */
    {
        uint8_t vd[16], vn[16];
        for (int b = 0; b < 16; b++) {
            vd[b] = (uint8_t)((b * 17 + 5) & 0xff);
            vn[b] = (uint8_t)((b * 31 + 11) & 0xff);
        }
        /* GF2P8AFFINEQB V0, V1, #0x63 & GF2P8MULB V0, V1 */
        const uint32_t w_aff = 0x00201800U | (1U << 5) | 0U;
        const uint32_t w_mul = 0x00201c00U | (1U << 5) | 0U;
        const int iters = 1000000;
        uint64_t t0 = mach_absolute_time();
        for (int i = 0; i < iters; i++) {
            (void)vphone_xlat_emulate_gfni(w_aff, vd, vn);
            (void)vphone_xlat_emulate_gfni(w_mul, vd, vn);
        }
        uint64_t t1 = mach_absolute_time();
        double ns = ticks_to_ns(t1 - t0);
        r.xlat_gfni_ns = ns / (double)(iters * 2);
        r.xlat_gfni_mops = ((double)(iters * 2) / 1e6) / (ns / 1e9);
        r.xlat_sink ^= vd[0];
    }

    /* 3. Hypervisor.framework VM session: hw_regs probe, HVC latency, hv_vm_protect, Shadow TTBR0 */
    if (hv_vm_create(NULL) != HV_SUCCESS) {
        return r;
    }
    r.hv_ok = true;

    if (__builtin_available(macOS 15.2, *)) {
        hv_vcpu_config_t vcfg = hv_vcpu_config_create();
        uint64_t pfr0 = 0, dfr0 = 0;
        if (vcfg) {
            if (hv_vcpu_config_get_feature_reg(vcfg, HV_FEATURE_REG_ID_AA64PFR0_EL1, &pfr0) == HV_SUCCESS)
                vphone_hv_g_has_csv2_2 = (((pfr0 >> 56) & 0xfU) >= 2U);
            if (hv_vcpu_config_get_feature_reg(vcfg, HV_FEATURE_REG_ID_AA64DFR0_EL1, &dfr0) == HV_SUCCESS)
                vphone_hv_g_has_dbg45 = ((((dfr0 >> 12) & 0xfU) + 1U) >= 6U && (((dfr0 >> 28) & 0xfU) + 1U) >= 2U);
        }
    }
    vphone_hv_probe_hw_scratch_regs();
    r.dbg45     = vphone_hv_g_has_dbg45;
    r.csv2_2    = vphone_hv_g_has_csv2_2;
    r.amair     = vphone_hv_g_has_amair;
    r.afsr0     = vphone_hv_g_has_afsr0;
    r.afsr1     = vphone_hv_g_has_afsr1;
    r.mdccint   = vphone_hv_g_has_mdccint;
    r.scxtnum0  = vphone_hv_g_has_scxtnum0;
    r.scxtnum1  = vphone_hv_g_has_scxtnum1;
    r.host_tlbi = vphone_hv_g_has_host_tlbi;

    /* 3a. HVC #0 round-trip latency */
    {
        const uint64_t ipa = 0x80000ULL;
        uint32_t *code = mmap(NULL, VPHONE_PAGE_SZ, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
        if (code != MAP_FAILED) {
            code[0] = 0xd4000002U; /* hvc #0 */
            code[1] = 0x17ffffffU; /* b -4 */
            sys_icache_invalidate(code, 8);
            if (hv_vm_map(code, ipa, VPHONE_PAGE_SZ, HV_MEMORY_READ | HV_MEMORY_EXEC) == HV_SUCCESS) {
                hv_vcpu_t v = 0;
                hv_vcpu_exit_t *ex = NULL;
                if (hv_vcpu_create(&v, &ex, NULL) == HV_SUCCESS) {
                    hv_vcpu_set_reg(v, HV_REG_PC, ipa);
                    hv_vcpu_set_reg(v, HV_REG_CPSR, 0x3c5ULL);
                    const int warmup = 2000;
                    const int iters = 50000;
                    for (int i = 0; i < warmup; i++) {
                        if (hv_vcpu_run(v) != HV_SUCCESS) break;
                    }
                    uint64_t t0 = mach_absolute_time();
                    int done = 0;
                    for (int i = 0; i < iters; i++) {
                        if (hv_vcpu_run(v) != HV_SUCCESS) break;
                        if (ex->reason == HV_EXIT_REASON_EXCEPTION) done++;
                    }
                    uint64_t t1 = mach_absolute_time();
                    if (done > 0) {
                        double ns = ticks_to_ns(t1 - t0);
                        r.hvc_ns = ns / (double)done;
                        r.hvc_mops = ((double)done / 1e6) / (ns / 1e9);
                    }
                    if (vphone_hv_g_has_host_tlbi) {
                        if (__builtin_available(macOS 27.0, *)) {
                            const int tlbi_iters = 20000;
                            uint64_t tt0 = mach_absolute_time();
                            for (int i = 0; i < tlbi_iters; i++) {
                                (void)hv_vcpu_invalidate_tlb(v, HV_TLBI_OP_VAAE1IS, (uint64_t)(i & 1023) << 2);
                            }
                            uint64_t tt1 = mach_absolute_time();
                            r.host_tlbi_ns = ticks_to_ns(tt1 - tt0) / (double)tlbi_iters;
                        }
                    }
                    hv_vcpu_destroy(v);
                }
                hv_vm_unmap(ipa, VPHONE_PAGE_SZ);
            }
            munmap(code, VPHONE_PAGE_SZ);
        }
    }

    /* 3b. hv_vm_protect syscall latency */
    {
        const uint64_t ipa = 0xc0000ULL;
        void *pg = mmap(NULL, VPHONE_PAGE_SZ, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
        if (pg != MAP_FAILED) {
            if (hv_vm_map(pg, ipa, VPHONE_PAGE_SZ, HV_MEMORY_READ | HV_MEMORY_EXEC) == HV_SUCCESS) {
                const int iters = 20000;
                uint64_t t0 = mach_absolute_time();
                for (int i = 0; i < iters; i++) {
                    hv_memory_flags_t fl = (i & 1)
                        ? (HV_MEMORY_READ | HV_MEMORY_EXEC)
                        : (HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC);
                    (void)hv_vm_protect(ipa, VPHONE_PAGE_SZ, fl);
                }
                uint64_t t1 = mach_absolute_time();
                r.protect_ns = ticks_to_ns(t1 - t0) / (double)iters;
                hv_vm_unmap(ipa, VPHONE_PAGE_SZ);
            }
            munmap(pg, VPHONE_PAGE_SZ);
        }
    }

    /* 3c. Shadow TTBR0 L1/L2/L3 walk & O(1) VA sync throughput */
    {
        const uint64_t dram_base = 0x800000000ULL;
        const uint64_t dram_size = 4ULL * 1024ULL * 1024ULL;
        const uint64_t shadow_ipa = dram_base + dram_size;
        uint8_t *ram = mmap(NULL, (size_t)dram_size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
        if (ram != MAP_FAILED) {
            /* Build L1@+0, L2@+16K, L3@+32K covering 2048 user 16K pages (32 MiB VA) */
            uint64_t l1_pa = dram_base;
            uint64_t l2_pa = dram_base + VPHONE_PAGE_SZ;
            uint64_t l3_pa = dram_base + 2ULL * VPHONE_PAGE_SZ;
            uint64_t *l1 = (uint64_t *)(ram + 0);
            uint64_t *l2 = (uint64_t *)(ram + VPHONE_PAGE_SZ);
            uint64_t *l3 = (uint64_t *)(ram + 2ULL * VPHONE_PAGE_SZ);
            l1[0] = l2_pa | 3ULL;
            l2[0] = l3_pa | 3ULL;
            for (uint64_t i = 0; i < 2048ULL; i++) {
                uint64_t pa = dram_base + 0x100000ULL + ((i & 63ULL) * VPHONE_PAGE_SZ);
                /* Normal user RW PTE with AF=1, SH=3 */
                l3[i] = pa | (1ULL << 10) | (3ULL << 8) | (1ULL << 6) | 3ULL;
            }
            vphone_shadow_reset_globals();
            vphone_shadow_t *sh = vphone_shadow_create(ram, dram_base, dram_size, shadow_ipa);
            if (sh) {
                bool tlbi = false;
                uint64_t sprr0 = 0x2010002030100000ULL, sprr1 = 0x2020a52a302abaf5ULL;
                /* Warm + measure full root sync */
                (void)vphone_shadow_sync_full(sh, l1_pa, sprr0, sprr1, &tlbi);
                const int full_iters = 500;
                uint64_t t0 = mach_absolute_time();
                for (int i = 0; i < full_iters; i++) {
                    vphone_shadow_bump_l3_dirty_gen();
                    (void)vphone_shadow_sync_full(sh, l1_pa, sprr0, sprr1, &tlbi);
                }
                uint64_t t1 = mach_absolute_time();
                double full_sec = ticks_to_ns(t1 - t0) / 1e9;
                r.shadow_sync_mptes = ((double)full_iters * 2048.0 / 1e6) / full_sec;

                /* Measure dirty-PTE full L3 rewrite throughput (mutates every PTE each iteration) */
                {
                    const int dirty_iters = 300;
                    uint64_t td0 = mach_absolute_time();
                    for (int i = 0; i < dirty_iters; i++) {
                        uint64_t toggle = ((uint64_t)(i & 1)) << 14;
                        for (uint64_t k = 0; k < 2048ULL; k++) l3[k] ^= toggle;
                        vphone_shadow_bump_l3_dirty_gen();
                        (void)vphone_shadow_sync_full(sh, l1_pa, sprr0, sprr1, &tlbi);
                    }
                    uint64_t td1 = mach_absolute_time();
                    double dirty_sec = ticks_to_ns(td1 - td0) / 1e9;
                    r.shadow_dirty_mptes = ((double)dirty_iters * 2048.0 / 1e6) / dirty_sec;
                }

                /* Measure O(1) single-VA shadow sync */
                const int va_iters = 200000;
                uint64_t t2 = mach_absolute_time();
                for (int i = 0; i < va_iters; i++) {
                    uint64_t idx = (uint64_t)(i & 2047);
                    (void)vphone_shadow_sync_va(sh, l1_pa, idx * VPHONE_PAGE_SZ, sprr0, sprr1, &tlbi);
                }
                uint64_t t3 = mach_absolute_time();
                r.shadow_va_ns = ticks_to_ns(t3 - t2) / (double)va_iters;
                vphone_shadow_destroy(sh);
            }
            munmap(ram, (size_t)dram_size);
        }
    }

    hv_vm_destroy();

    /* 4. Snapshot ram.base parallel pread throughput (256 MiB temporary file) */
    {
        const uint64_t sz = 256ULL << 20;
        char tmp_path[128];
        snprintf(tmp_path, sizeof(tmp_path), "/tmp/vphone_bench_ram_%d_%u.bin", (int)getpid(), arc4random());
        int fd = open(tmp_path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
        if (fd >= 0) {
            const size_t chunk = 4U << 20;
            uint8_t *buf = malloc(chunk);
            uint8_t *ram = mmap(NULL, (size_t)sz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
            if (buf && ram != MAP_FAILED) {
                memset(buf, 0x5a, chunk);
                bool wok = true;
                for (uint64_t off = 0; off < sz; off += chunk) {
                    if (write(fd, buf, chunk) != (ssize_t)chunk) { wok = false; break; }
                }
                close(fd);
                fd = -1;
                if (wok) {
                    uint64_t ts0 = mach_absolute_time();
                    int rc = vphone_hv_snap_read_ram_base(tmp_path, ram, sz);
                    uint64_t ts1 = mach_absolute_time();
                    if (rc == 0) {
                        double sec = ticks_to_ns(ts1 - ts0) / 1e9;
                        if (sec > 0.0) r.snap_ram_read_gibs = ((double)sz / (1024.0 * 1024.0 * 1024.0)) / sec;
                    }
                }
            }
            if (fd >= 0) close(fd);
            if (ram && ram != MAP_FAILED) munmap(ram, (size_t)sz);
            free(buf);
            (void)unlink(tmp_path);
        }
    }

    return r;
}

static void *run_hv_micro_thread(void *arg) {
    hv_micro_result_t *out = (hv_micro_result_t *)arg;
    *out = run_hv_micro_body();
    return NULL;
}

static hv_micro_result_t run_hv_micro(void) {
    hv_micro_result_t res;
    memset(&res, 0, sizeof(res));
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    (void)pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INTERACTIVE, 0);
    pthread_t th;
    if (pthread_create(&th, &attr, run_hv_micro_thread, &res) == 0) {
        pthread_join(th, NULL);
    } else {
        res = run_hv_micro_body();
    }
    pthread_attr_destroy(&attr);
    return res;
}

/* ==================== Host Metal 3DMark-Class Benchmark ==================== */

static NSString *const k_metal_bench_src = @""
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct VSOut { float4 pos [[position]]; float3 nrm; float3 worldPos; float2 uv; };\n"
"vertex VSOut pbr_vs(uint vid [[vertex_id]], uint iid [[instance_id]], constant float &t [[buffer(0)]]) {\n"
"    const float3 cube[36] = {\n"
"        {-1,-1, 1},{ 1,-1, 1},{ 1, 1, 1},{-1,-1, 1},{ 1, 1, 1},{-1, 1, 1},\n"
"        { 1,-1,-1},{-1,-1,-1},{-1, 1,-1},{ 1,-1,-1},{-1, 1,-1},{ 1, 1,-1},\n"
"        {-1, 1, 1},{ 1, 1, 1},{ 1, 1,-1},{-1, 1, 1},{ 1, 1,-1},{-1, 1,-1},\n"
"        {-1,-1,-1},{ 1,-1,-1},{ 1,-1, 1},{-1,-1,-1},{ 1,-1, 1},{-1,-1, 1},\n"
"        { 1,-1, 1},{ 1,-1,-1},{ 1, 1,-1},{ 1,-1, 1},{ 1, 1,-1},{ 1, 1, 1},\n"
"        {-1,-1,-1},{-1,-1, 1},{-1, 1, 1},{-1,-1,-1},{-1, 1, 1},{-1, 1,-1}\n"
"    };\n"
"    uint gx = iid & 31u; uint gy = (iid >> 5) & 31u;\n"
"    float3 p = cube[vid % 36u] * 0.045f;\n"
"    float a = t + float(iid) * 0.017f;\n"
"    float ca = cos(a), sa = sin(a);\n"
"    float3 rp = float3(p.x * ca - p.z * sa, p.y, p.x * sa + p.z * ca);\n"
"    float3 off = float3((float(gx) - 15.5f) * 0.062f, (float(gy) - 15.5f) * 0.062f, 0.35f + 0.25f * sin(a * 0.5f));\n"
"    VSOut o;\n"
"    float3 wp = rp + off;\n"
"    o.worldPos = wp;\n"
"    o.nrm = normalize(rp);\n"
"    o.uv = float2(float(gx) / 31.0f, float(gy) / 31.0f);\n"
"    o.pos = float4(wp.x / (0.6f + wp.z), wp.y / (0.6f + wp.z), clamp(wp.z * 0.5f, 0.01f, 0.99f), 1.0f);\n"
"    return o;\n"
"}\n"
"fragment float4 pbr_fs(VSOut in [[stage_in]], constant float &t [[buffer(0)]]) {\n"
"    float3 N = normalize(in.nrm);\n"
"    float3 V = normalize(float3(0.0f, 0.0f, -1.5f) - in.worldPos);\n"
"    float3 L0 = normalize(float3(sin(t), 0.7f, -cos(t)));\n"
"    float3 L1 = normalize(float3(-0.6f, -0.5f, -0.8f));\n"
"    float3 albedo = float3(0.25f + 0.65f * in.uv.x, 0.35f + 0.5f * in.uv.y, 0.75f - 0.4f * in.uv.x);\n"
"    float3 col = albedo * 0.08f;\n"
"    for (int k = 0; k < 2; k++) {\n"
"        float3 L = (k == 0) ? L0 : L1;\n"
"        float3 H = normalize(L + V);\n"
"        float ndl = max(dot(N, L), 0.0f);\n"
"        float ndh = max(dot(N, H), 0.0f);\n"
"        float spec = pow(ndh, 32.0f) * 0.6f;\n"
"        col += (albedo * ndl + float3(spec)) * ((k == 0) ? float3(1.1f, 0.95f, 0.85f) : float3(0.4f, 0.6f, 1.0f));\n"
"    }\n"
"    return float4(col, 1.0f);\n"
"}\n"
"kernel void fp32_fma_bench(device float4 *out [[buffer(0)]], constant uint &reps [[buffer(1)]], uint gid [[thread_position_in_grid]]) {\n"
"    float4 a = float4(1.0001f + float(gid & 63u) * 1e-4f, 1.0002f, 1.0003f, 1.0004f);\n"
"    float4 b = float4(0.9997f, 0.9998f, 0.9999f, 0.9996f);\n"
"    float4 c = float4(0.0003f, 0.0002f, 0.0001f, 0.0004f);\n"
"    float4 d = a;\n"
"    for (uint i = 0; i < reps; i++) {\n"
"        a = fma(a, b, c); d = fma(d, b, c);\n"
"        a = fma(a, b, c); d = fma(d, b, c);\n"
"        a = fma(a, b, c); d = fma(d, b, c);\n"
"        a = fma(a, b, c); d = fma(d, b, c);\n"
"    }\n"
"    out[gid] = a + d;\n"
"}\n";

typedef struct {
    bool   ok;
    double render_fps;
    double render_ms;
    double gtexels_s;
    double mtris_s;
    double compute_gflops;
    uint64_t gpu_mem_mb;
} metal_micro_result_t;

static metal_micro_result_t run_metal_micro(NSString *__autoreleasing *out_gpu_name) {
    metal_micro_result_t r;
    memset(&r, 0, sizeof(r));
    if (out_gpu_name) *out_gpu_name = @"none";

    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) return r;
    if (out_gpu_name) *out_gpu_name = dev.name ?: @"Apple GPU";
    r.gpu_mem_mb = dev.recommendedMaxWorkingSetSize >> 20;

    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:k_metal_bench_src options:nil error:&err];
    if (!lib) {
        fprintf(stderr, "[BENCH] Metal shader compile failed: %s\n", err.localizedDescription.UTF8String);
        return r;
    }
    id<MTLCommandQueue> q = [dev newCommandQueue];
    if (!q) return r;

    /* 1. 3D Rasterization @ 1488x2266 (vphone native display resolution), 1024 instances x 12 tris = 12,288 tris/frame */
    {
        const NSUInteger W = 1488, H = 2266, INST = 1024;
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:@"pbr_vs"];
        pd.fragmentFunction = [lib newFunctionWithName:@"pbr_fs"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
        id<MTLRenderPipelineState> rps = [dev newRenderPipelineStateWithDescriptor:pd error:&err];

        MTLDepthStencilDescriptor *dsd = [MTLDepthStencilDescriptor new];
        dsd.depthCompareFunction = MTLCompareFunctionLess;
        dsd.depthWriteEnabled = YES;
        id<MTLDepthStencilState> dss = [dev newDepthStencilStateWithDescriptor:dsd];

        MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                      width:W height:H mipmapped:NO];
        cd.usage = MTLTextureUsageRenderTarget;
        cd.storageMode = MTLStorageModePrivate;
        id<MTLTexture> colorTex = [dev newTextureWithDescriptor:cd];

        MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                                      width:W height:H mipmapped:NO];
        dd.usage = MTLTextureUsageRenderTarget;
        dd.storageMode = MTLStorageModePrivate;
        id<MTLTexture> depthTex = [dev newTextureWithDescriptor:dd];

        if (rps && dss && colorTex && depthTex) {
            const int warmup = 10, frames = 120;
            for (int f = 0; f < warmup + frames; f++) {
                if (f == warmup) {
                    /* Sync GPU before timing window */
                    id<MTLCommandBuffer> syncCB = [q commandBuffer];
                    [syncCB commit];
                    [syncCB waitUntilCompleted];
                }
                if (f == warmup) {
                    /* Start timer right after warmup drain */
                    uint64_t t0 = mach_absolute_time();
                    for (int k = 0; k < frames; k++) {
                        @autoreleasepool {
                            id<MTLCommandBuffer> cb = [q commandBuffer];
                            MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
                            rpd.colorAttachments[0].texture = colorTex;
                            rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
                            rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
                            rpd.colorAttachments[0].clearColor = MTLClearColorMake(0.05, 0.06, 0.08, 1.0);
                            rpd.depthAttachment.texture = depthTex;
                            rpd.depthAttachment.loadAction = MTLLoadActionClear;
                            rpd.depthAttachment.storeAction = MTLStoreActionDontCare;
                            rpd.depthAttachment.clearDepth = 1.0;

                            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
                            [enc setRenderPipelineState:rps];
                            [enc setDepthStencilState:dss];
                            float tval = (float)k * 0.03f;
                            [enc setVertexBytes:&tval length:sizeof(tval) atIndex:0];
                            [enc setFragmentBytes:&tval length:sizeof(tval) atIndex:0];
                            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:36 instanceCount:INST];
                            [enc endEncoding];
                            [cb commit];
                            if (k == frames - 1) [cb waitUntilCompleted];
                        }
                    }
                    uint64_t t1 = mach_absolute_time();
                    double sec = ticks_to_ns(t1 - t0) / 1e9;
                    r.render_fps = (double)frames / sec;
                    r.render_ms = (sec * 1e3) / (double)frames;
                    r.gtexels_s = ((double)W * (double)H * r.render_fps) / 1e9;
                    r.mtris_s = ((double)(INST * 12U) * r.render_fps) / 1e6;
                    r.ok = true;
                    break;
                }
                @autoreleasepool {
                    id<MTLCommandBuffer> cb = [q commandBuffer];
                    MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
                    rpd.colorAttachments[0].texture = colorTex;
                    rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rpd.colorAttachments[0].storeAction = MTLStoreActionDontCare;
                    rpd.depthAttachment.texture = depthTex;
                    rpd.depthAttachment.loadAction = MTLLoadActionClear;
                    rpd.depthAttachment.storeAction = MTLStoreActionDontCare;
                    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
                    [enc setRenderPipelineState:rps];
                    [enc setDepthStencilState:dss];
                    float tval = (float)f * 0.03f;
                    [enc setVertexBytes:&tval length:sizeof(tval) atIndex:0];
                    [enc setFragmentBytes:&tval length:sizeof(tval) atIndex:0];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:36 instanceCount:INST];
                    [enc endEncoding];
                    [cb commit];
                }
            }
        }
    }

    /* 2. Metal FP32 Compute Peak Throughput (FMA) */
    {
        id<MTLFunction> fn = [lib newFunctionWithName:@"fp32_fma_bench"];
        id<MTLComputePipelineState> cps = fn ? [dev newComputePipelineStateWithFunction:fn error:&err] : nil;
        if (cps) {
            const uint32_t nthreads = 262144U;
            const uint32_t reps = 512U;
            const int dispatches = 16;
            id<MTLBuffer> outBuf = [dev newBufferWithLength:(NSUInteger)nthreads * 16U options:MTLResourceStorageModePrivate];
            MTLSize tg = MTLSizeMake(MIN((NSUInteger)256, cps.maxTotalThreadsPerThreadgroup), 1, 1);
            MTLSize grid = MTLSizeMake(nthreads, 1, 1);

            /* Warmup */
            {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
                [enc setComputePipelineState:cps];
                [enc setBuffer:outBuf offset:0 atIndex:0];
                [enc setBytes:&reps length:sizeof(reps) atIndex:1];
                [enc dispatchThreads:grid threadsPerThreadgroup:tg];
                [enc endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
            }
            uint64_t t0 = mach_absolute_time();
            for (int d = 0; d < dispatches; d++) {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
                [enc setComputePipelineState:cps];
                [enc setBuffer:outBuf offset:0 atIndex:0];
                [enc setBytes:&reps length:sizeof(reps) atIndex:1];
                [enc dispatchThreads:grid threadsPerThreadgroup:tg];
                [enc endEncoding];
                [cb commit];
                if (d == dispatches - 1) [cb waitUntilCompleted];
            }
            uint64_t t1 = mach_absolute_time();
            double sec = ticks_to_ns(t1 - t0) / 1e9;
            /* Each loop iter: 8 float4 FMAs = 8 * 4 * 2 = 64 FLOPs */
            double total_flops = (double)dispatches * (double)nthreads * (double)reps * 64.0;
            r.compute_gflops = (total_flops / 1e9) / sec;
            r.ok = true;
        }
    }
    return r;
}

/* ==================== Firmware / CloudOS Matrix Runner ==================== */

static NSDictionary *run_single_vm_case(NSString *hvPath, NSString *label, NSString *fwDir,
                                        NSArray<NSString *> *extraArgs, int wdSec) {
    NSString *tmpJson = [NSString stringWithFormat:@"/tmp/vphone_bench_%d_%u.json",
                         (int)getpid(), arc4random()];
    NSMutableArray<NSString *> *args = [NSMutableArray arrayWithArray:@[
        @"--fw-dir", fwDir,
        @"--wd", [NSString stringWithFormat:@"%d", wdSec],
        @"--headless",
        @"--bench-json", tmpJson,
    ]];
    [args addObjectsFromArray:extraArgs];

    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:hvPath];
    task.arguments = args;
    NSPipe *outPipe = [NSPipe pipe];
    task.standardOutput = outPipe;
    task.standardError = outPipe;

    uint64_t t0 = mach_absolute_time();
    NSError *launchErr = nil;
    if (![task launchAndReturnError:&launchErr]) {
        return @{
            @"label": label,
            @"fw_dir": fwDir,
            @"status": @"LAUNCH_ERR",
            @"error": launchErr.localizedDescription ?: @"launch failed",
        };
    }

    NSData *rawOut = [[outPipe fileHandleForReading] readDataToEndOfFile];
    [task waitUntilExit];
    uint64_t t1 = mach_absolute_time();
    double wall_ms = ticks_to_ns(t1 - t0) / 1e6;

    NSString *logStr = [[NSString alloc] initWithData:rawOut encoding:NSUTF8StringEncoding]
                    ?: [[NSString alloc] initWithData:rawOut encoding:NSISOLatin1StringEncoding]
                    ?: @"";
    BOOL hasPanic = ([logStr rangeOfString:@"panic(cpu"].location != NSNotFound) ||
                    ([logStr rangeOfString:@"PVPANIC"].location != NSNotFound) ||
                    ([logStr rangeOfString:@"Init failed:"].location != NSNotFound);

    NSDictionary *benchJson = nil;
    NSData *jdata = [NSData dataWithContentsOfFile:tmpJson];
    if (jdata) {
        benchJson = [NSJSONSerialization JSONObjectWithData:jdata options:0 error:nil];
    }
    [[NSFileManager defaultManager] removeItemAtPath:tmpJson error:nil];

    double fw_ms = 0, launchd_ms = 0, frame_ms = 0, first_uart_ms = 0;
    uint64_t hvc_tot = 0, s3_hvc = 0, ttbr0_rd = 0, el0_ec0 = 0, el0_x1 = 0, el0_gfni = 0, frames = 0, code_copies = 0;
    BOOL aot_hit = NO;
    if ([benchJson isKindOfClass:[NSDictionary class]]) {
        NSDictionary *tm = benchJson[@"timings_ms"];
        NSDictionary *hv = benchJson[@"hvc"];
        NSDictionary *sh = benchJson[@"shadow"];
        NSDictionary *pg = benchJson[@"subsystems"][@"pg"];
        fw_ms         = [tm[@"fw_load"] doubleValue];
        first_uart_ms = [tm[@"first_uart"] doubleValue];
        launchd_ms    = [tm[@"launchd"] doubleValue];
        frame_ms      = [tm[@"first_frame"] doubleValue];
        hvc_tot       = [hv[@"total"] unsignedLongLongValue];
        s3_hvc        = [hv[@"s3_hvc"] unsignedLongLongValue];
        ttbr0_rd      = [hv[@"ttbr0_rd"] unsignedLongLongValue];
        el0_ec0       = [hv[@"el0_ec0"] unsignedLongLongValue];
        el0_x1        = [hv[@"el0_x1"] unsignedLongLongValue];
        el0_gfni      = [hv[@"el0_gfni"] unsignedLongLongValue];
        code_copies   = [sh[@"code_copies"] unsignedLongLongValue];
        frames        = [pg[@"frames"] unsignedLongLongValue];
        aot_hit       = [benchJson[@"aot_cache_hit"] boolValue];
    }

    BOOL passed = (!hasPanic && task.terminationStatus == 0 && benchJson != nil && (launchd_ms > 0.0 || hvc_tot > 10000ULL));
    NSString *status = passed ? @"PASS" : (hasPanic ? @"PANIC" : @"FAIL");

    printf("  %-36s %-5s fw=%6.1fms launchd=%6.1fms frame=%6.1fms hvc=%8llu s3=%6llu t0r=%5llu ec0=%6llu cc=%3llu aot=%d\n",
           label.UTF8String, status.UTF8String, fw_ms, launchd_ms, frame_ms,
           (unsigned long long)hvc_tot, (unsigned long long)s3_hvc, (unsigned long long)ttbr0_rd,
           (unsigned long long)el0_ec0, (unsigned long long)code_copies, aot_hit ? 1 : 0);
    fflush(stdout);

    NSMutableDictionary *entry = [NSMutableDictionary dictionaryWithDictionary:@{
        @"label": label,
        @"fw_dir": fwDir,
        @"status": status,
        @"exit_code": @(task.terminationStatus),
        @"wall_ms": @(wall_ms),
        @"aot_cache_hit": @(aot_hit),
        @"fw_load_ms": @(fw_ms),
        @"first_uart_ms": @(first_uart_ms),
        @"launchd_ms": @(launchd_ms),
        @"first_frame_ms": @(frame_ms),
        @"hvc_total": @(hvc_tot),
        @"s3_hvc": @(s3_hvc),
        @"ttbr0_rd": @(ttbr0_rd),
        @"el0_ec0": @(el0_ec0),
        @"el0_x1": @(el0_x1),
        @"el0_gfni": @(el0_gfni),
        @"code_copies": @(code_copies),
        @"frames": @(frames),
    }];
    if (benchJson) entry[@"raw"] = benchJson;
    return entry;
}

static void write_json_obj(id obj, NSString *path) {
    if (!path.length) return;
    NSError *err = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:obj
                                                   options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                     error:&err];
    if (data) [data writeToFile:path atomically:YES];
}

static NSString *query_core_tiers(void) {
    uint64_t n = sysctl_u64("hw.nperflevels");
    if (n == 0 || n > 8) n = 2;
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (uint64_t i = 0; i < n; i++) {
        char key_cnt[64], key_name[64];
        snprintf(key_cnt, sizeof(key_cnt), "hw.perflevel%llu.physicalcpu", (unsigned long long)i);
        snprintf(key_name, sizeof(key_name), "hw.perflevel%llu.name", (unsigned long long)i);
        uint64_t cnt = sysctl_u64(key_cnt);
        if (cnt == 0) continue;
        NSString *name = sysctl_string(key_name);
        NSString *tag = @"C";
        if ([name isEqualToString:@"Super"]) tag = @"S";
        else if ([name isEqualToString:@"Performance"]) tag = @"P";
        else if ([name isEqualToString:@"Efficiency"]) tag = @"E";
        else if (name.length > 0) tag = [[name substringToIndex:1] uppercaseString];
        [parts addObject:[NSString stringWithFormat:@"%llu%@", (unsigned long long)cnt, tag]];
    }
    return parts.count > 0 ? [parts componentsJoinedByString:@"+"] : @"unknown";
}

static void write_matrix_markdown(NSDictionary *hostInfo, NSArray<NSDictionary *> *results, NSString *path) {
    if (!path.length) return;
    NSMutableString *md = [NSMutableString string];
    [md appendFormat:@"# vphone-bench Matrix Results — %@\n\n", hostInfo[@"cpu_brand"]];
    [md appendFormat:@"- **OS**: macOS %@ (%@) | **Cores**: %@ (%@) | **RAM**: %@ GiB | **SIP**: %@\n",
     hostInfo[@"os_version"], hostInfo[@"os_build"], hostInfo[@"ncpu"],
     hostInfo[@"core_tiers"], hostInfo[@"ram_gb"], hostInfo[@"sip"]];
    [md appendFormat:@"- **GPU**: %@\n\n", hostInfo[@"gpu_name"]];
    [md appendString:@"| Combination | Status | AOT | fw_load (ms) | launchd (ms) | first_frame (ms) | HVC Total | S3 HVC | TTBR0 Rd | EL0 EC0 | CodeCopies | Frames |\n"];
    [md appendString:@"|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|\n"];
    NSUInteger passCnt = 0;
    for (NSDictionary *r in results) {
        if ([r[@"status"] isEqualToString:@"PASS"]) passCnt++;
        [md appendFormat:@"| %@ | %@ | %@ | %.2f | %.2f | %.2f | %llu | %llu | %llu | %llu | %llu | %llu |\n",
         r[@"label"], r[@"status"], [r[@"aot_cache_hit"] boolValue] ? @"HIT" : @"COLD",
         [r[@"fw_load_ms"] doubleValue], [r[@"launchd_ms"] doubleValue], [r[@"first_frame_ms"] doubleValue],
         [r[@"hvc_total"] unsignedLongLongValue], [r[@"s3_hvc"] unsignedLongLongValue],
         [r[@"ttbr0_rd"] unsignedLongLongValue], [r[@"el0_ec0"] unsignedLongLongValue],
         [r[@"code_copies"] unsignedLongLongValue], [r[@"frames"] unsignedLongLongValue]];
    }
    [md appendFormat:@"\n**Summary**: %lu / %lu PASSED.\n", (unsigned long)passCnt, (unsigned long)results.count];
    [md writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

/* ==================== CLI Entrypoint ==================== */

static void usage(void) {
    fprintf(stderr,
            "Usage:\n"
            "  vphone-bench --micro [--json <out.json>]\n"
            "  vphone-bench --matrix <fw-matrix-dir> [--hv <vphone-hv>] [--wd <sec>] [--smp <n>]\n"
            "               [--filter <substr>] [--skip-stress] [--json <out.json>] [--md <out.md>]\n");
}

int main(int argc, char **argv) {
    @autoreleasepool {
        BOOL modeMicro = NO;
        NSString *matrixDir = nil;
        NSString *hvPath = nil;
        NSString *jsonOut = nil;
        NSString *mdOut = nil;
        NSString *filterSub = nil;
        int wdSec = 10;
        int smp = 2;
        BOOL skipStress = NO;

        for (int i = 1; i < argc; i++) {
            if (!strcmp(argv[i], "--micro")) modeMicro = YES;
            else if (!strcmp(argv[i], "--matrix") && i + 1 < argc) matrixDir = [NSString stringWithUTF8String:argv[++i]];
            else if (!strcmp(argv[i], "--hv") && i + 1 < argc) hvPath = [NSString stringWithUTF8String:argv[++i]];
            else if (!strcmp(argv[i], "--json") && i + 1 < argc) jsonOut = [NSString stringWithUTF8String:argv[++i]];
            else if (!strcmp(argv[i], "--md") && i + 1 < argc) mdOut = [NSString stringWithUTF8String:argv[++i]];
            else if (!strcmp(argv[i], "--filter") && i + 1 < argc) filterSub = [NSString stringWithUTF8String:argv[++i]];
            else if (!strcmp(argv[i], "--wd") && i + 1 < argc) wdSec = atoi(argv[++i]);
            else if (!strcmp(argv[i], "--smp") && i + 1 < argc) smp = atoi(argv[++i]);
            else if (!strcmp(argv[i], "--skip-stress")) skipStress = YES;
            else if (!strcmp(argv[i], "-h") || !strcmp(argv[i], "--help")) { usage(); return 0; }
            else { fprintf(stderr, "Unknown arg: %s\n", argv[i]); usage(); return 2; }
        }

        if (!modeMicro && !matrixDir) {
            usage();
            return 2;
        }

        vphone_hv_qos_init_process();
        (void)pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);

        NSString *gpuName = @"unknown";
        metal_micro_result_t metalRes = run_metal_micro(&gpuName);
        NSDictionary *hostInfo = @{
            @"cpu_brand": sysctl_string("machdep.cpu.brand_string"),
            @"ncpu": @(sysctl_u64("hw.ncpu")),
            @"nperflevels": @(sysctl_u64("hw.nperflevels")),
            @"core_tiers": query_core_tiers(),
            @"pcores": @(sysctl_u64("hw.perflevel0.physicalcpu")),
            @"ecores": @(sysctl_u64("hw.perflevel1.physicalcpu")),
            @"ram_gb": @(sysctl_u64("hw.memsize") >> 30),
            @"os_version": sysctl_string("kern.osproductversion"),
            @"os_build": sysctl_string("kern.osversion"),
            @"sip": query_sip_status(),
            @"gpu_name": gpuName,
            @"gpu_working_set_mb": @(metalRes.gpu_mem_mb),
        };

        NSMutableDictionary *root = [NSMutableDictionary dictionaryWithDictionary:@{
            @"host": hostInfo,
        }];

        if (modeMicro) {
            spe_tier_micro_result_t spe = run_spe_tier_micro();
            hv_micro_result_t hv = run_hv_micro();
            char qos_sum[64] = {0};
            vphone_hv_qos_summary(qos_sum, sizeof(qos_sum));
            printf("=== vphone-bench --micro ===\n");
            printf("Host:   %s | %llu cores (%s) | %llu GiB | macOS %s (%s)\n",
                   [hostInfo[@"cpu_brand"] UTF8String],
                   [hostInfo[@"ncpu"] unsignedLongLongValue],
                   [hostInfo[@"core_tiers"] UTF8String],
                   [hostInfo[@"ram_gb"] unsignedLongLongValue],
                   [hostInfo[@"os_version"] UTF8String],
                   [hostInfo[@"os_build"] UTF8String]);
            printf("SIP:    %s\n", [hostInfo[@"sip"] UTF8String]);
            printf("QoS:    %s | 1T peak = %.2f GHz | all-core:", qos_sum, spe.peak_1c_ghz);
            if (spe.n_super) printf(" S(%u)=%.2f GHz", spe.n_super, spe.super_ghz);
            if (spe.n_perf)  printf(" P(%u)=%.2f GHz", spe.n_perf,  spe.perf_ghz);
            if (spe.n_eff)   printf(" E(%u)=%.2f GHz", spe.n_eff,   spe.eff_ghz);
            printf("\n");
            printf("HWRegs: dbg45=%d csv2_2=%d amair=%d afsr0=%d afsr1=%d mdccint=%d scxtnum0=%d scxtnum1=%d host_tlbi=%d\n",
                   hv.dbg45, hv.csv2_2, hv.amair, hv.afsr0, hv.afsr1, hv.mdccint, hv.scxtnum0, hv.scxtnum1, hv.host_tlbi);
            printf("HV:     HVC round-trip = %.1f ns (%.2f M/s) | hv_vm_protect = %.1f ns/call | host_tlbi = %.1f ns\n",
                   hv.hvc_ns, hv.hvc_mops, hv.protect_ns, hv.host_tlbi_ns);
            printf("Xlat:   ARM64E_X1 lower = %.2f GiB/s (%.1f M insns/s) | GFNI = %.2f M ops/s (%.1f ns/op)\n",
                   hv.xlat_x1_gibs, hv.xlat_x1_mins, hv.xlat_gfni_mops, hv.xlat_gfni_ns);
            printf("Shadow: TTBR0 sync = %.2f M PTEs/s | dirty = %.2f M PTEs/s | O(1) VA sync = %.1f ns/op | SnapRAM = %.2f GiB/s\n",
                   hv.shadow_sync_mptes, hv.shadow_dirty_mptes, hv.shadow_va_ns, hv.snap_ram_read_gibs);
            printf("Metal:  %s | 3D PBR 1488x2266 = %.1f FPS (%.2f ms, %.2f Gtex/s, %.1f Mtris/s) | FP32 Compute = %.1f GFLOPS\n",
                   gpuName.UTF8String, metalRes.render_fps, metalRes.render_ms,
                   metalRes.gtexels_s, metalRes.mtris_s, metalRes.compute_gflops);

            root[@"micro"] = @{
                @"qos_policy": [NSString stringWithUTF8String:qos_sum],
                @"spe_tiers": @{
                    @"peak_1c_ghz": @(spe.peak_1c_ghz),
                    @"super_cores": @(spe.n_super),
                    @"super_ghz": @(spe.super_ghz),
                    @"perf_cores": @(spe.n_perf),
                    @"perf_ghz": @(spe.perf_ghz),
                    @"eff_cores": @(spe.n_eff),
                    @"eff_ghz": @(spe.eff_ghz),
                },
                @"hw_regs": @{
                    @"dbg45": @(hv.dbg45 ? 1 : 0),
                    @"csv2_2": @(hv.csv2_2 ? 1 : 0),
                    @"amair": @(hv.amair ? 1 : 0),
                    @"afsr0": @(hv.afsr0 ? 1 : 0),
                    @"afsr1": @(hv.afsr1 ? 1 : 0),
                    @"mdccint": @(hv.mdccint ? 1 : 0),
                    @"scxtnum0": @(hv.scxtnum0 ? 1 : 0),
                    @"scxtnum1": @(hv.scxtnum1 ? 1 : 0),
                    @"host_tlbi": @(hv.host_tlbi ? 1 : 0),
                },
                @"hvc_ns": @(hv.hvc_ns),
                @"hvc_mops": @(hv.hvc_mops),
                @"hv_vm_protect_ns": @(hv.protect_ns),
                @"host_tlbi_ns": @(hv.host_tlbi_ns),
                @"xlat_x1_gibs": @(hv.xlat_x1_gibs),
                @"xlat_x1_mins": @(hv.xlat_x1_mins),
                @"xlat_gfni_mops": @(hv.xlat_gfni_mops),
                @"xlat_gfni_ns": @(hv.xlat_gfni_ns),
                @"shadow_sync_mptes": @(hv.shadow_sync_mptes),
                @"shadow_dirty_mptes": @(hv.shadow_dirty_mptes),
                @"shadow_va_ns": @(hv.shadow_va_ns),
                @"snap_ram_read_gibs": @(hv.snap_ram_read_gibs),
                @"metal_render_fps": @(metalRes.render_fps),
                @"metal_render_ms": @(metalRes.render_ms),
                @"metal_gtexels_s": @(metalRes.gtexels_s),
                @"metal_mtris_s": @(metalRes.mtris_s),
                @"metal_compute_gflops": @(metalRes.compute_gflops),
            };
        }

        if (matrixDir) {
            if (!hvPath) {
                NSString *selfDir = [[NSString stringWithUTF8String:argv[0]] stringByDeletingLastPathComponent];
                hvPath = [selfDir stringByAppendingPathComponent:@"vphone-hv"];
                if (![[NSFileManager defaultManager] isExecutableFileAtPath:hvPath]) {
                    hvPath = @"./vphone-hv";
                }
            }
            NSFileManager *fm = [NSFileManager defaultManager];
            NSArray<NSString *> *items = [[fm contentsOfDirectoryAtPath:matrixDir error:nil]
                sortedArrayUsingSelector:@selector(compare:)];
            NSMutableArray<NSDictionary *> *results = [NSMutableArray array];
            NSString *smpStr = [NSString stringWithFormat:@"%d", smp];
            NSString *fw272Path = nil;

            printf("=== vphone-bench --matrix (%s) ===\n", matrixDir.UTF8String);
            for (NSString *name in items) {
                if (![name hasPrefix:@"fw-"]) continue;
                if (filterSub && [name rangeOfString:filterSub].location == NSNotFound) continue;
                NSString *full = [matrixDir stringByAppendingPathComponent:name];
                BOOL isDir = NO;
                if (![fm fileExistsAtPath:full isDirectory:&isDir] || !isDir) continue;
                if ([name isEqualToString:@"fw-27.2"]) fw272Path = full;

                NSDictionary *res = run_single_vm_case(hvPath, name, full, @[ @"--smp", smpStr ], wdSec);
                [results addObject:res];
            }

            if (!skipStress && fw272Path) {
                printf("--- Stress & Cold/Warm AOT Modes (fw-27.2) ---\n");
                [results addObject:run_single_vm_case(hvPath, @"fw-27.2 [cold --no-aot-cache]", fw272Path,
                                                      @[ @"--smp", smpStr, @"--no-aot-cache" ], wdSec)];
                [results addObject:run_single_vm_case(hvPath, @"fw-27.2 [warm AOT cache]", fw272Path,
                                                      @[ @"--smp", smpStr ], wdSec)];
                [results addObject:run_single_vm_case(hvPath, @"fw-27.2 [smp=4]", fw272Path,
                                                      @[ @"--smp", @"4" ], wdSec)];
                [results addObject:run_single_vm_case(hvPath, @"fw-27.2 [ram=4096 smp=2]", fw272Path,
                                                      @[ @"--smp", @"2", @"--ram", @"4096" ], wdSec)];
                NSString *osep = [fw272Path stringByAppendingPathComponent:@"OpenSEP.bin"];
                if ([fm isReadableFileAtPath:osep]) {
                    [results addObject:run_single_vm_case(hvPath, @"fw-27.2 [smp=4 sepos-preboot]", fw272Path,
                                                          @[ @"--smp", @"4", @"--sepos-preboot" ], wdSec)];
                }
            }

            root[@"matrix"] = results;
            if (mdOut) write_matrix_markdown(hostInfo, results, mdOut);
        }

        if (jsonOut) write_json_obj(root, jsonOut);
    }
    return 0;
}
