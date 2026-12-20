#define _DARWIN_C_SOURCE
#define __STDC_WANT_LIB_EXT1__ 1
#include "vphone_hv_main_internal.h"

#include <CommonCrypto/CommonDigest.h>
#include <errno.h>
#include <fcntl.h>
#include <libkern/OSCacheControl.h>
#include <limits.h>
#include <malloc/malloc.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

/* ==================== Cross-VM Host-Wide Read-Only Firmware Cache ==================== */

#define MAX_RO_CACHE_SEGS 12U
#define RO_PROMOTED_FLAG  0x8000U

typedef struct {
    uint64_t  gpa;
    uint64_t  len;
    uint16_t *promoted;
    bool      stage2_mapped;
} ro_cache_seg_t;

static pthread_mutex_t g_ro_cache_lock = PTHREAD_MUTEX_INITIALIZER;
static ro_cache_seg_t  g_ro_segs[MAX_RO_CACHE_SEGS];
static uint32_t        g_ro_seg_cnt = 0U;

bool vphone_hv_boot_handle_ro_write_fault(uint64_t ipa);

static bool prefill_shm_page(int shm_fd, const void *src, uint64_t ram_off) {
    void *alias = mmap(NULL, VPHONE_PAGE_SZ, PROT_READ | PROT_WRITE, MAP_SHARED, shm_fd, (off_t)ram_off);
    if (alias == MAP_FAILED) return false;
    memcpy(alias, src, VPHONE_PAGE_SZ);
    __asm__ volatile("dsb ishst" ::: "memory");
    munmap(alias, VPHONE_PAGE_SZ);
    return true;
}

void vphone_hv_boot_reset_ro_cache(void) {
    pthread_mutex_lock(&g_ro_cache_lock);
    for (uint32_t i = 0; i < g_ro_seg_cnt; i++) {
        free(g_ro_segs[i].promoted);
        g_ro_segs[i] = (ro_cache_seg_t){0};
    }
    g_ro_seg_cnt = 0U;
    pthread_mutex_unlock(&g_ro_cache_lock);
}

static int open_ro_cache_dir(void) {
    const char *home = getenv("HOME");
    if (!home || home[0] != '/') return -1;
    char p1[PATH_MAX], p2[PATH_MAX], p3[PATH_MAX];
    if (snprintf(p1, sizeof(p1), "%s/Library", home) >= (int)sizeof(p1) ||
        snprintf(p2, sizeof(p2), "%s/Library/Caches", home) >= (int)sizeof(p2) ||
        snprintf(p3, sizeof(p3), "%s/Library/Caches/com.vphone.hypervisor", home) >= (int)sizeof(p3)) return -1;
    (void)mkdir(p1, 0700); (void)mkdir(p2, 0700); (void)mkdir(p3, 0700);
    int dfd = open(p3, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (dfd < 0) return -1;
    struct stat st;
    if (fstat(dfd, &st) != 0 || !S_ISDIR(st.st_mode) || st.st_uid != getuid()) { close(dfd); return -1; }
    if ((st.st_mode & 077) != 0) (void)fchmod(dfd, 0700);
    return dfd;
}

static bool verify_cache_fd(int fd, const uint8_t *expected, size_t len) {
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != getuid() ||
        st.st_nlink != 1 || (uint64_t)st.st_size != (uint64_t)len) return false;
    void *chk = mmap(NULL, len, PROT_READ, MAP_SHARED, fd, 0);
    if (chk == MAP_FAILED) return false;
    bool match = (memcmp(chk, expected, len) == 0);
    munmap(chk, len);
    return match;
}

static bool map_cached_ro_fd(int fd, uint64_t gpa, uint64_t len) {
    if (fd < 0 || !len || len > (uint64_t)UINT32_MAX || g_ro_seg_cnt >= MAX_RO_CACHE_SEGS ||
        (gpa & (VPHONE_PAGE_SZ - 1ULL)) != 0ULL || (len & (VPHONE_PAGE_SZ - 1ULL)) != 0ULL) {
        return false;
    }
    size_t npages = (size_t)(len / VPHONE_PAGE_SZ);
    uint16_t *promoted = calloc(npages ? npages : 1U, sizeof(*promoted));
    if (!promoted) return false;

    uint64_t ram_off = gpa - vphone_hv_g_dram_base;
    /* XNU AppleHV requires MAP_PRIVATE (VM_INHERIT_COPY) on O_RDONLY file vnodes for Stage-2
     * hv_vm_map(HV_MEMORY_READ | HV_MEMORY_EXEC), and ParavirtualizedGraphics / Metal IOGPUMemory
     * requires PROT_READ | PROT_WRITE across the full [ram, ram + dram_size] host range. Physical
     * vnode UBC pages remain 100% Clean (0 B Dirty) and shared host-wide across VMs because
     * Stage-2 omits HV_MEMORY_WRITE (trapping any guest write to CoW) and the VMM never writes them. */
    void *m = mmap(vphone_hv_g_ram + ram_off, (size_t)len, PROT_READ | PROT_WRITE, MAP_FIXED | MAP_PRIVATE, fd, 0);
    if (m == MAP_FAILED) {
        free(promoted);
        if (vphone_hv_g_ram_fd >= 0) {
            (void)mmap(vphone_hv_g_ram + ram_off, (size_t)len, PROT_READ | PROT_WRITE,
                       MAP_FIXED | MAP_SHARED, vphone_hv_g_ram_fd, (off_t)ram_off);
        }
        return false;
    }
    sys_icache_invalidate(vphone_hv_g_ram + ram_off, (size_t)len);

    /* Defer Stage-2 mapping to vphone_hv_boot_map_dram() as a single contiguous RX extent per
     * segment so we stay well within AppleHV's per-VM Stage-2 VMA table capacity. */
    pthread_mutex_lock(&g_ro_cache_lock);
    g_ro_segs[g_ro_seg_cnt++] = (ro_cache_seg_t){ gpa, len, promoted, false };
    pthread_mutex_unlock(&g_ro_cache_lock);
    return true;
}

static bool map_cached_ro_range(int dir_fd, uint64_t gpa, const uint8_t *buf, uint64_t len,
                                char out_fname[72]) {
    if (out_fname) out_fname[0] = '\0';
    if (dir_fd < 0 || !len || len > (uint64_t)UINT32_MAX || g_ro_seg_cnt >= MAX_RO_CACHE_SEGS ||
        (gpa & (VPHONE_PAGE_SZ - 1ULL)) != 0ULL || (len & (VPHONE_PAGE_SZ - 1ULL)) != 0ULL) {
        return false;
    }
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(buf, (CC_LONG)len, digest);
    char fname[72];
    static const char hex[] = "0123456789abcdef";
    for (size_t i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        fname[i * 2] = hex[(digest[i] >> 4) & 0xfU];
        fname[i * 2 + 1] = hex[digest[i] & 0xfU];
    }
    memcpy(fname + 64, ".seg", 5);

    int fd = openat(dir_fd, fname, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd >= 0 && !verify_cache_fd(fd, buf, (size_t)len)) { close(fd); fd = -1; (void)unlinkat(dir_fd, fname, 0); }
    if (fd < 0) {
        char tmpname[112];
        snprintf(tmpname, sizeof(tmpname), ".ro.%s.%u.%u", fname, (unsigned)getpid(), arc4random());
        int tfd = openat(dir_fd, tmpname, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0400);
        if (tfd >= 0) {
            size_t done = 0;
            while (done < (size_t)len) {
                ssize_t w = write(tfd, buf + done, (size_t)len - done);
                if (w < 0) { if (errno == EINTR) continue; break; }
                done += (size_t)w;
            }
            bool ok = (done == (size_t)len);
            if (ok) { (void)fchmod(tfd, 0400); (void)fsync(tfd); if (renameat(dir_fd, tmpname, dir_fd, fname) != 0) ok = false; }
            if (!ok) (void)unlinkat(dir_fd, tmpname, 0);
            close(tfd);
        }
        fd = openat(dir_fd, fname, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
        if (fd >= 0 && !verify_cache_fd(fd, buf, (size_t)len)) { close(fd); fd = -1; }
    }
    if (fd < 0) return false;

    bool mapped = map_cached_ro_fd(fd, gpa, len);
    close(fd);
    if (mapped && out_fname) memcpy(out_fname, fname, 69);
    return mapped;
}

typedef struct {
    uint64_t gpa;
    uint64_t len;
    uint64_t head_len;
    uint64_t al_start;
    uint64_t al_len;
    uint64_t tail_pa;
    uint64_t tail_len;
    uint64_t head_mut_off;
    uint64_t tail_mut_off;
    char     seg_fname[72];
} aot_ro_desc_t;

static void stage_ro_segment(int dir_fd, uint64_t seg_pa, const uint8_t *seg_buf, uint64_t seg_sz,
                             aot_ro_desc_t *out_desc, bool *out_all_cached) {
    if (out_desc) memset(out_desc, 0, sizeof(*out_desc));
    if (!seg_buf || seg_sz == 0ULL) return;
    uint64_t db = vphone_hv_g_dram_base;
    uint64_t al_start = VPHONE_ALIGN16K(seg_pa);
    uint64_t al_end = (seg_pa + seg_sz) & ~(uint64_t)(VPHONE_PAGE_SZ - 1ULL);
    if (out_desc) {
        out_desc->gpa = seg_pa;
        out_desc->len = seg_sz;
    }

    if (al_start > seg_pa) {
        uint64_t head_len = (al_start < seg_pa + seg_sz) ? (al_start - seg_pa) : seg_sz;
        memcpy(vphone_hv_g_ram + (seg_pa - db), seg_buf, (size_t)head_len);
        if (out_desc) out_desc->head_len = head_len;
    }
    if (al_end > al_start) {
        uint64_t al_len = al_end - al_start;
        const uint8_t *al_buf = seg_buf + (al_start - seg_pa);
        char fname[72];
        if (map_cached_ro_range(dir_fd, al_start, al_buf, al_len, fname)) {
            if (out_desc) {
                out_desc->al_start = al_start;
                out_desc->al_len = al_len;
                memcpy(out_desc->seg_fname, fname, sizeof(fname));
            }
        } else {
            if (out_all_cached) *out_all_cached = false;
            memcpy(vphone_hv_g_ram + (al_start - db), al_buf, (size_t)al_len);
            sys_icache_invalidate(vphone_hv_g_ram + (al_start - db), (size_t)al_len);
        }
    }
    if (al_end >= al_start && seg_pa + seg_sz > al_end) {
        uint64_t tail_len = (seg_pa + seg_sz) - al_end;
        memcpy(vphone_hv_g_ram + (al_end - db), seg_buf + (al_end - seg_pa), (size_t)tail_len);
        if (out_desc) {
            out_desc->tail_pa = al_end;
            out_desc->tail_len = tail_len;
        }
    }
}

bool vphone_hv_boot_map_dram(void) {
    if (!vphone_hv_g_ram || vphone_hv_g_dram_size == 0ULL) return false;
    pthread_mutex_lock(&g_ro_cache_lock);
    uint64_t db = vphone_hv_g_dram_base;
    uint64_t pos = db;
    uint64_t end = db + vphone_hv_g_dram_size;
    bool ok = true;

    for (uint32_t i = 0; i < g_ro_seg_cnt && ok; i++) {
        uint64_t sgpa = g_ro_segs[i].gpa;
        uint64_t slen = g_ro_segs[i].len;
        if (sgpa > pos) {
            if (hv_vm_map(vphone_hv_g_ram + (pos - db), pos, sgpa - pos,
                          HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC) != HV_SUCCESS) {
                ok = false;
                break;
            }
        }
        if (!g_ro_segs[i].stage2_mapped) {
            size_t npages = (size_t)(slen / VPHONE_PAGE_SZ), p = 0U;
            while (p < npages) {
                bool rw = (g_ro_segs[i].promoted[p] & RO_PROMOTED_FLAG) != 0U;
                size_t p_end = p + 1U;
                while (p_end < npages && (((g_ro_segs[i].promoted[p_end] & RO_PROMOTED_FLAG) != 0U) == rw)) p_end++;
                uint64_t roff = (uint64_t)p * VPHONE_PAGE_SZ, rlen = (uint64_t)(p_end - p) * VPHONE_PAGE_SZ;
                hv_memory_flags_t fl = rw ? (HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC)
                                          : (HV_MEMORY_READ | HV_MEMORY_EXEC);
                if (hv_vm_map(vphone_hv_g_ram + (sgpa - db) + roff, sgpa + roff, rlen, fl) != HV_SUCCESS) {
                    ok = false;
                    break;
                }
                p = p_end;
            }
            if (ok) g_ro_segs[i].stage2_mapped = true;
        }
        pos = sgpa + slen;
    }
    if (ok && pos < end) {
        if (hv_vm_map(vphone_hv_g_ram + (pos - db), pos, end - pos,
                      HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC) != HV_SUCCESS) {
            ok = false;
        }
    }
    pthread_mutex_unlock(&g_ro_cache_lock);
    return ok;
}

static bool promote_ro_page_locked(ro_cache_seg_t *seg, size_t pidx, uint16_t init_mask) {
    if (vphone_hv_g_ram_fd < 0) return false;
    uint64_t db = vphone_hv_g_dram_base;
    size_t npages = (size_t)(seg->len / VPHONE_PAGE_SZ);
    uint64_t pa = seg->gpa + (uint64_t)pidx * VPHONE_PAGE_SZ;
    uint64_t ram_off = pa - db;

    if (!prefill_shm_page(vphone_hv_g_ram_fd, vphone_hv_g_ram + ram_off, ram_off)) {
        return false;
    }

    size_t r0 = pidx, r1 = pidx + 1U;
    while (r0 > 0U && !(seg->promoted[r0 - 1U] & RO_PROMOTED_FLAG)) r0--;
    while (r1 < npages && !(seg->promoted[r1] & RO_PROMOTED_FLAG)) r1++;
    uint64_t r_start = seg->gpa + (uint64_t)r0 * VPHONE_PAGE_SZ;
    uint64_t r_end = seg->gpa + (uint64_t)r1 * VPHONE_PAGE_SZ;

    /* Quiesce peer AP vCPUs around the contiguous Stage-2 unmap + split remap so no peer
     * executes from [r_start, r_end) while the run is split. */
    if (seg->stage2_mapped) vphone_hv_vcpu_pause_peers_for_remap();

    if (seg->stage2_mapped && hv_vm_unmap(r_start, r_end - r_start) != HV_SUCCESS) {
        vphone_hv_vcpu_resume_peers_after_remap();
        return false;
    }
    void *m = mmap(vphone_hv_g_ram + ram_off, VPHONE_PAGE_SZ,
                   PROT_READ | PROT_WRITE, MAP_FIXED | MAP_SHARED,
                   vphone_hv_g_ram_fd, (off_t)ram_off);
    if (m == MAP_FAILED) {
        if (seg->stage2_mapped) {
            (void)hv_vm_map(vphone_hv_g_ram + (r_start - db), r_start, r_end - r_start,
                            HV_MEMORY_READ | HV_MEMORY_EXEC);
            vphone_hv_vcpu_resume_peers_after_remap();
        }
        return false;
    }
    sys_icache_invalidate(vphone_hv_g_ram + ram_off, VPHONE_PAGE_SZ);
    if (seg->stage2_mapped) {
        bool left_ok = (pa == r_start) ||
            (hv_vm_map(vphone_hv_g_ram + (r_start - db), r_start, pa - r_start,
                       HV_MEMORY_READ | HV_MEMORY_EXEC) == HV_SUCCESS);
        bool mid_ok = left_ok &&
            (hv_vm_map(vphone_hv_g_ram + ram_off, pa, VPHONE_PAGE_SZ,
                       HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC) == HV_SUCCESS);
        bool right_ok = mid_ok && ((pa + VPHONE_PAGE_SZ == r_end) ||
            (hv_vm_map(vphone_hv_g_ram + (pa + VPHONE_PAGE_SZ - db), pa + VPHONE_PAGE_SZ,
                       r_end - (pa + VPHONE_PAGE_SZ), HV_MEMORY_READ | HV_MEMORY_EXEC) == HV_SUCCESS));
        if (!right_ok) {
            if (left_ok && pa > r_start) (void)hv_vm_unmap(r_start, pa - r_start);
            if (mid_ok) (void)hv_vm_unmap(pa, VPHONE_PAGE_SZ);
            (void)hv_vm_map(vphone_hv_g_ram + (r_start - db), r_start, r_end - r_start,
                            HV_MEMORY_READ | HV_MEMORY_EXEC);
            vphone_hv_vcpu_resume_peers_after_remap();
            return false;
        }
        vphone_hv_vcpu_resume_peers_after_remap();
    }
    seg->promoted[pidx] = (uint16_t)(RO_PROMOTED_FLAG | init_mask);
    return true;
}

bool vphone_hv_boot_ensure_ram_writable(uint64_t gpa, size_t len) {
    if (len == 0 || !vphone_hv_g_ram || !vphone_hv_valid_dram(gpa, len)) return false;
    uint64_t db = vphone_hv_g_dram_base;
    uint64_t start_pa = gpa & ~(uint64_t)(VPHONE_PAGE_SZ - 1ULL);
    uint64_t end_pa = VPHONE_ALIGN16K(gpa + (uint64_t)len);
    if (end_pa < start_pa || end_pa > db + vphone_hv_g_dram_size) {
        end_pa = db + vphone_hv_g_dram_size;
    }

    vphone_hv_vcpu_enter_remap_trap();
    pthread_mutex_lock(&g_ro_cache_lock);
    bool ok = true;
    for (uint32_t i = 0; i < g_ro_seg_cnt && ok; i++) {
        ro_cache_seg_t *seg = &g_ro_segs[i];
        uint64_t seg_end = seg->gpa + seg->len;
        if (end_pa <= seg->gpa || start_pa >= seg_end) continue;

        uint64_t ov_start = (start_pa > seg->gpa) ? start_pa : seg->gpa;
        uint64_t ov_end = (end_pa < seg_end) ? end_pa : seg_end;
        for (uint64_t pa = ov_start; pa < ov_end; pa += VPHONE_PAGE_SZ) {
            size_t pidx = (size_t)((pa - seg->gpa) / VPHONE_PAGE_SZ);
            if (seg->promoted[pidx] & RO_PROMOTED_FLAG) continue;
            if (!promote_ro_page_locked(seg, pidx, 0U)) { ok = false; break; }
        }
    }
    pthread_mutex_unlock(&g_ro_cache_lock);
    vphone_hv_vcpu_leave_remap_trap();
    return ok;
}

bool vphone_hv_boot_handle_ro_write_fault(uint64_t ipa) {
    if (!vphone_hv_g_ram || !vphone_hv_valid_dram(ipa, 1)) return false;
    uint64_t page_ipa = ipa & ~(uint64_t)(VPHONE_PAGE_SZ - 1ULL);
    uint16_t cpu_bit = (vphone_hv_t_cpu && vphone_hv_t_cpu->cpu_id < VPHONE_MAX_AP_CPUS)
        ? (uint16_t)(1U << vphone_hv_t_cpu->cpu_id)
        : (uint16_t)(1U << VPHONE_MAX_AP_CPUS);
    bool handled = false;

    vphone_hv_vcpu_enter_remap_trap();
    pthread_mutex_lock(&g_ro_cache_lock);
    for (uint32_t i = 0; i < g_ro_seg_cnt; i++) {
        ro_cache_seg_t *seg = &g_ro_segs[i];
        if (page_ipa < seg->gpa || page_ipa >= seg->gpa + seg->len) continue;
        size_t pidx = (size_t)((page_ipa - seg->gpa) / VPHONE_PAGE_SZ);
        uint16_t st = seg->promoted[pidx];
        if (!(st & RO_PROMOTED_FLAG)) {
            handled = promote_ro_page_locked(seg, pidx, cpu_bit);
        } else if (!(st & cpu_bit)) {
            /* Allow at most one retry per peer vCPU that faulted concurrently on RX Stage-2;
             * any repeat fault on an already-RW page returns false to prevent trap loops. */
            seg->promoted[pidx] = (uint16_t)(st | cpu_bit);
            handled = true;
        }
        break;
    }
    pthread_mutex_unlock(&g_ro_cache_lock);
    vphone_hv_vcpu_leave_remap_trap();
    return handled;
}

/* ==================== GXF / SPTM / Kernel Binary Rewriting ==================== */

static void rewrite_gxf_insns(uint8_t *buf, size_t len, uint32_t flags) {
    static const struct { uint32_t flag, mask, match, hvc_base; } tbl[] = {
        {RW_TTBR0,0xffffffe0U,0xd5382000U,0x4500U},{RW_TTBR0,0xffffffe0U,0xd5182000U,0x4520U},{RW_TTBR0,0xffffffe0U,0xd5181000U,0x4540U},{RW_EXC | RW_TTBR0,0xffffffe0U,0xd5381000U,0x4560U},
        {RW_VBAR, 0xffffffe0U,0xd538c000U,0x47a0U},{RW_VBAR, 0xffffffe0U,0xd518c000U,0x47c0U},{RW_EXC,  0xffffffe0U,0xd5384000U,0x4600U},
        {RW_EXC,  0xffffffe0U,0xd5184000U,0x4620U},{RW_EXC,  0xffffffe0U,0xd5384020U,0x4640U},{RW_EXC,  0xffffffe0U,0xd5184020U,0x4660U},
        {RW_EXC,  0xffffffe0U,0xd5385200U,0x4680U},{RW_EXC,  0xffffffe0U,0xd5185200U,0x46a0U},{RW_EXC,  0xffffffe0U,0xd5386000U,0x46c0U},
        {RW_EXC,  0xffffffe0U,0xd5186000U,0x46e0U},
    };
    for (size_t p = 0; p + 4 <= len; p += 4) {
        uint32_t w = 0, nw = 0; memcpy(&w, buf + p, 4);
        if ((w & 0xffffffe0U) == 0x00201420U) nw = 0xd4000002U | ((0x4740U + (w & 0x1fU)) << 5);
        else if (w == 0x00201400U) nw = 0xd4000002U | (0x4760U << 5);
        else if ((flags & RW_ERET) && w == 0xd69f03e0U) nw = 0xd4000002U | (0x4761U << 5);
        else if ((flags & RW_SVC) && (w & 0xffe0001fU) == 0xd4000001U) nw = 0xd4000002U | ((0x4800U + ((w >> 5) & 0xffffU)) << 5);
        else if ((flags & RW_PAN) && (w & 0xffffffe0U) == 0xd5384260U) nw = 0xd2a00800U | (w & 0x1fU); /* MRS Xt, PAN -> MOVZ Xt, #0x40, LSL #16 */
        else if ((flags & RW_PAN) && (w == 0xd500409fU || w == 0xd500419fU)) nw = 0xd503201fU; /* MSR PAN, #0/#1 -> NOP */
        else if ((flags & RW_S3) && ((w & 0xffffffe0U) == 0xd51002c0U || (w & 0xffffffe0U) == 0xd51003c0U ||
                 (w & 0xffffffe0U) == 0xd51002e0U || (w & 0xffffffe0U) == 0xd51003e0U ||
                 (vphone_hv_g_has_afsr0 && (w & 0xffffffe0U) == 0xd5185100U) ||
                 (!vphone_hv_g_has_afsr0 && vphone_hv_g_has_mdccint && (w & 0xffffffe0U) == 0xd5100200U) ||
                 (vphone_hv_g_has_amair && (w & 0xffffffe0U) == 0xd518a300U) ||
                 (w & 0xffffffe0U) == 0xd518d020U ||
                 (vphone_hv_g_has_scxtnum0 && (w & 0xffffffe0U) == 0xd51bd0e0U) ||
                 (vphone_hv_g_has_dbg45 && vphone_hv_g_has_scxtnum1 && (w & 0xffffffe0U) == 0xd518d0e0U) ||
                 (vphone_hv_g_has_csv2_2 && ((w & 0xffffffe0U) == 0xd51bd0e0U || (!vphone_hv_g_has_dbg45 && (w & 0xffffffe0U) == 0xd518d0e0U))) ||
                 (vphone_hv_g_has_dbg45 && ((w & 0xffffffe0U) == 0xd5100480U || (w & 0xffffffe0U) == 0xd5100580U ||
                  (w & 0xffffffe0U) == 0xd51004a0U || (w & 0xffffffe0U) == 0xd51005a0U)))) nw = 0xd503201fU;
        else if ((flags & RW_S3) && (w & 0xffd00000U) == 0xd5100000U && ((w >> 12) & 0xfU) == 15U) {
            uint32_t key = w & ~0x1fU, rt = w & 0x1fU;
            if      (key == 0xd53efa20U) nw = 0xd53003c0U | rt; /* MRS TPIDR_GL1  -> DBGWVR3_EL1 */
            else if (key == 0xd51efa20U) nw = 0xd51003c0U | rt; /* MSR TPIDR_GL1  -> DBGWVR3_EL1 */
            else if (vphone_hv_g_has_afsr0 && key == 0xd53efa80U) nw = 0xd5385100U | rt; /* MRS ASPSR_GL1  -> AFSR0_EL1 */
            else if (vphone_hv_g_has_afsr0 && key == 0xd51efa80U) nw = 0xd5185100U | rt; /* MSR ASPSR_GL1  -> AFSR0_EL1 */
            else if (vphone_hv_g_has_mdccint && key == 0xd53efa80U) nw = 0xd5300200U | rt; /* MRS ASPSR_GL1 -> MDCCINT_EL1 */
            else if (vphone_hv_g_has_mdccint && key == 0xd51efa80U) nw = 0xd5100200U | rt; /* MSR ASPSR_GL1 -> MDCCINT_EL1 */
            else if ((vphone_hv_g_has_csv2_2 || vphone_hv_g_has_scxtnum0) && key == 0xd53ef1a0U) nw = 0xd53bd0e0U | rt; /* MRS SPRR_PERM_EL0 -> SCXTNUM_EL0 */
            else if (vphone_hv_g_has_amair && key == 0xd53ef1c0U) nw = 0xd538a300U | rt; /* MRS SPRR_PERM_EL1 -> AMAIR_EL1 */
            else if (vphone_hv_scxt1_backs_sprr1() && key == 0xd53ef1c0U) nw = 0xd538d0e0U | rt; /* MRS SPRR_PERM_EL1 -> SCXTNUM_EL1 */
            else if (key == 0xd53cf080U) nw = 0xd2800220U | rt; /* MRS S3_4_c15_c0_4 -> MOVZ Xt, #0x11 */
            else if (key == 0xd51cf080U) nw = 0xd503201fU;      /* MSR S3_4_c15_c0_4 -> NOP */
            else if (vphone_hv_g_has_dbg45 && key == 0xd53efa60U) nw = 0xd5300580U | rt; /* MRS SPSR_GL1 -> DBGBVR5_EL1 */
            else if (vphone_hv_g_has_dbg45 && key == 0xd51efa60U) nw = 0xd5100580U | rt; /* MSR SPSR_GL1 -> DBGBVR5_EL1 */
            else if (vphone_hv_g_has_dbg45 && key == 0xd53efac0U) nw = 0xd5300480U | rt; /* MRS ELR_GL1  -> DBGBVR4_EL1 */
            else if (vphone_hv_g_has_dbg45 && key == 0xd51efac0U) nw = 0xd5100480U | rt; /* MSR ELR_GL1  -> DBGBVR4_EL1 */
            else if (key == 0xd53ef800U) nw = 0xd5385120U | rt; /* MRS GXF_STATUS -> AFSR1_EL1 */
            else if (vphone_hv_g_has_csv2_2 && key == 0xd53efa60U) nw = 0xd538d0e0U | rt; /* MRS SPSR_GL1   -> SCXTNUM_EL1 */
            else if (vphone_hv_g_has_csv2_2 && key == 0xd51efa60U) nw = 0xd518d0e0U | rt; /* MSR SPSR_GL1   -> SCXTNUM_EL1 */
            else if (key == 0xd53efaa0U) nw = 0xd538d020U | rt; /* MRS ESR_GL1    -> CONTEXTIDR_EL1 */
            else if (key == 0xd51efaa0U) nw = 0xd518d020U | rt; /* MSR ESR_GL1    -> CONTEXTIDR_EL1 */
            else {
                uint32_t idx = vphone_hv_g_s3_desc_cnt;
                for (uint32_t i = 0; i < vphone_hv_g_s3_desc_cnt; i++) if (vphone_hv_g_s3_descs[i] == key) { idx = i; break; }
                if (idx == vphone_hv_g_s3_desc_cnt && vphone_hv_g_s3_desc_cnt < MAX_S3_DESCS) vphone_hv_g_s3_descs[vphone_hv_g_s3_desc_cnt++] = key;
                nw = 0xd4000002U | ((0x8000U | (idx << 5) | rt) << 5);
            }
        } else if ((flags & RW_TTBR0) && vphone_hv_scxt1_backs_ttbr0() && (w & 0xffffffe0U) == 0xd5382000U) {
            nw = 0xd538d0e0U | (w & 0x1fU); /* MRS TTBR0_EL1 -> SCXTNUM_EL1 */
        } else if ((flags & RW_TTBR0) && vphone_hv_g_has_dbg45 && vphone_hv_g_has_scxtnum1 && (w & 0xffffffe0U) == 0xd518d0e0U) {
            nw = 0xd503201fU; /* MSR SCXTNUM_EL1 -> NOP */
        } else for (size_t i = 0; i < sizeof(tbl) / sizeof(tbl[0]); i++) {
            if ((flags & tbl[i].flag) && (w & tbl[i].mask) == tbl[i].match) { nw = 0xd4000002U | ((tbl[i].hvc_base + (w & 0x1fU)) << 5); break; }
        }
        if (nw) memcpy(buf + p, &nw, 4);
    }
}

static void patch_images_in_buffers(
    vphone_hv_vmm_ctx_t *vctx,
    uint64_t top_of_k,
    uint64_t va_base,
    uint64_t sptm_ro,
    uint64_t sptm_rx_pa,
    uint8_t *srx,
    uint64_t sptm_rx_sz,
    uint8_t *trx,
    uint64_t txm_rx_sz,
    uint8_t *tbx,
    uint64_t txm_bx_sz,
    uint8_t *krx,
    uint64_t kc_rx_sz,
    uint8_t *kbx,
    uint64_t kc_bx_sz,
    uint64_t kc_rx_va,
    bool flush_icache
) {
    memset(vctx, 0, sizeof(*vctx));
    uint64_t vb = va_base ? va_base : 0xfffffe0000000000ULL;
    vctx->top_of_k = top_of_k;
    vctx->va_base = vb;
    vctx->sptm_ro_pa = sptm_ro;
    vctx->sptm_rx_pa = sptm_rx_pa;
    vctx->kc_rx_va = kc_rx_va;
    vctx->sep_stage_pa = 0x09800000ULL;

    bool has_sptm_rx = (srx != NULL && sptm_rx_sz > 0ULL);
    bool has_kc_rx = (krx != NULL && kc_rx_sz > 0ULL);

    vphone_fw_find_hooks(
        has_kc_rx ? krx : NULL,
        has_kc_rx ? (size_t)kc_rx_sz : 0,
        vctx->kc_rx_va,
        has_sptm_rx ? srx : NULL,
        has_sptm_rx ? (size_t)sptm_rx_sz : 0,
        sptm_ro,
        vphone_hv_g_dram_base,
        &vctx->hooks
    );

    const struct { uint8_t *buf; uint64_t sz; uint32_t fl; } rwt[5] = {
        {trx, txm_rx_sz,  RW_SVC},
        {tbx, txm_bx_sz,  RW_SVC},
        {krx, kc_rx_sz,   RW_S3 | RW_PAN | RW_TTBR0},
        {kbx, kc_bx_sz,   RW_S3 | RW_PAN | RW_TTBR0},
        {srx, sptm_rx_sz, RW_ERET | RW_VBAR | RW_S3 | RW_EXC | RW_TTBR0},
    };

    if (has_sptm_rx && sptm_rx_sz >= 0x80ULL) {
        size_t stramp = 0;
        for (size_t o = (size_t)sptm_rx_sz - 0x80; o >= (size_t)sptm_rx_sz / 2; o -= 16) {
            static const uint8_t z[24] = {0};
            if (!memcmp(srx + o, z, 24)) { stramp = o; break; }
        }
        for (size_t p = 4; p + 4 <= (size_t)sptm_rx_sz && stramp; p += 4) {
            if (p >= stramp && p < stramp + 24) continue;
            uint32_t w = 0, pw = 0; memcpy(&w, srx + p, 4); memcpy(&pw, srx + p - 4, 4);
            if (w == 0xd69f03e0U && pw == 0xa9400400U) {
                int64_t rel = ((int64_t)stramp - (int64_t)(p - 4)) / 4;
                if (rel >= -(1LL << 25) && rel < (1LL << 25)) {
                    static const uint32_t tramp[6] = {
                        0xd53002c1U, 0xb5000061U, 0xa9400400U,
                        0xd69f03e0U, 0xa9400400U, 0xd408ec22U,
                    };
                    uint32_t br = 0x14000000U | ((uint32_t)rel & 0x03ffffffU), nop = 0xd503201fU;
                    memcpy(srx + stramp, tramp, sizeof(tramp));
                    memcpy(srx + p - 4, &br, 4);
                    memcpy(srx + p, &nop, 4);
                }
            }
        }
    }

    for (size_t i = 0; i < 5; i++) {
        if (rwt[i].buf && rwt[i].sz > 0ULL) {
            rewrite_gxf_insns(rwt[i].buf, (size_t)rwt[i].sz, rwt[i].fl);
        }
    }

    if (has_sptm_rx && sptm_rx_sz >= 0x80ULL) {
        for (size_t o = (size_t)sptm_rx_sz - 0x80; o >= (size_t)sptm_rx_sz / 2; o -= 16) {
            uint32_t w0 = 0, w1 = 0, w2 = 0, w3 = 0;
            memcpy(&w0, srx + o, 4);
            memcpy(&w1, srx + o + 4, 4);
            memcpy(&w2, srx + o + 8, 4);
            memcpy(&w3, srx + o + 12, 4);
            if (w0 == 0xd53002c1U && w1 == 0xb5000061U && w2 == 0xa9400400U && w3 == 0xd408ec22U) {
                uint32_t er = 0xd69f03e0U; memcpy(srx + o + 12, &er, 4); break;
            }
        }
    }

    if (has_kc_rx && kc_rx_sz >= 0x40ULL) {
        size_t tramp_off = 0, tramp_eret_skip = 0;
        for (size_t o = (size_t)kc_rx_sz - 0x40; o >= (size_t)kc_rx_sz / 2; o -= 16) {
            static const uint8_t z[24] = {0};
            if (!memcmp(krx + o, z, 24)) { tramp_off = o; break; }
        }
        for (size_t p = 4; p + 4 <= (size_t)kc_rx_sz; p += 4) {
            if (tramp_off && p >= tramp_off && p < tramp_off + 24) continue;
            uint32_t w = 0, pw = 0; memcpy(&w, krx + p, 4); memcpy(&pw, krx + p - 4, 4);
            if (w != 0xd69f03e0U || (tramp_eret_skip && p == tramp_eret_skip)) continue;
            if (pw == 0xa9408400U && tramp_off) {
                int64_t rel = ((int64_t)tramp_off - (int64_t)(p - 4)) / 4;
                if (rel >= -(1LL << 25) && rel < (1LL << 25)) {
                    static const uint32_t tramp[6] = {
                        0xd53002c1U, 0xb5000061U, 0xa9408400U,
                        0xd69f03e0U, 0xa9408400U, 0xd408ec22U,
                    };
                    uint32_t br = 0x14000000U | ((uint32_t)rel & 0x03ffffffU);
                    if (!tramp_eret_skip) {
                        memcpy(krx + tramp_off, tramp, sizeof(tramp));
                        tramp_eret_skip = tramp_off + 12;
                    }
                    memcpy(krx + p - 4, &br, 4);
                }
            }
            uint32_t h = 0xd408ec22U; memcpy(krx + p, &h, 4);
        }
    }

    if (has_kc_rx && vctx->hooks.serial_putc_off && vctx->hooks.serial_putc_off + 8ULL <= kc_rx_sz) {
        uint32_t sh[2] = {0xd40a0aa2U, 0xd65f03c0U};
        memcpy(krx + vctx->hooks.serial_putc_off, sh, 8);
    }
    if (has_sptm_rx && vctx->hooks.sptm_printf_off && vctx->hooks.sptm_printf_off + 4ULL <= sptm_rx_sz) {
        uint32_t w = 0xd40a0ac2U;
        memcpy(srx + vctx->hooks.sptm_printf_off, &w, 4);
    }
    if (has_kc_rx && vctx->hooks.el0_ec0_hook_va >= vctx->kc_rx_va) {
        size_t hoff = (size_t)(vctx->hooks.el0_ec0_hook_va - vctx->kc_rx_va);
        if (hoff + 4 <= (size_t)kc_rx_sz) {
            uint32_t obl = 0, h = 0xd4000002U | (0x5058U << 5);
            memcpy(&obl, krx + hoff, 4);
            memcpy(krx + hoff, &h, 4);
            int64_t bl_off = (int64_t)((int32_t)(obl << 6) >> 6) * 4;
            vctx->el0_ec0_fallback_va = (uint64_t)((int64_t)vctx->hooks.el0_ec0_hook_va + bl_off);
        }
    }
    if (has_sptm_rx && sptm_rx_sz >= 0x80ULL) {
        for (size_t o = (size_t)sptm_rx_sz - 0x80; o >= (size_t)sptm_rx_sz / 2; o -= 16) {
            static const uint8_t z[120] = {0};
            static const uint32_t stub[30] = {
                /* +0:   TLBI VMALLE1     */ 0xd5033a9fU, 0xd508871fU, 0xd503379fU, 0xd5033fdfU, 0xd40a0ae2U,
                /* +20:  TLBI VAE1, X0    */ 0xd5033a9fU, 0xd5088720U, 0xd503379fU, 0xd5033fdfU, 0xd40a0ae2U,
                /* +40:  TLBI ASIDE1, X0  */ 0xd5033a9fU, 0xd5088740U, 0xd503379fU, 0xd5033fdfU, 0xd40a0ae2U,
                /* +60:  TLBI VMALLE1IS   */ 0xd5033a9fU, 0xd508831fU, 0xd5033b9fU, 0xd5033fdfU, 0xd40a0ae2U,
                /* +80:  TLBI VAAE1IS, X0 */ 0xd5033a9fU, 0xd5088360U, 0xd5033b9fU, 0xd5033fdfU, 0xd40a0ae2U,
                /* +100: TLBI ASIDE1IS,X0 */ 0xd5033a9fU, 0xd5088340U, 0xd5033b9fU, 0xd5033fdfU, 0xd40a0ae2U,
            };
            if (memcmp(srx + o, z, sizeof(z))) continue;
            memcpy(srx + o, stub, sizeof(stub));
            vctx->tlbi_stub_pa = sptm_rx_pa + o;
            vctx->tlbi_stub_va = vb + (vctx->tlbi_stub_pa - vphone_hv_g_dram_base);
            break;
        }
    }
    if (!vctx->tlbi_stub_pa) fprintf(stderr, "[VMM] WARN: no free space in SPTM-rx for TLBI stub\n");
    if (has_sptm_rx && sptm_rx_sz >= 0x800ULL) {
        for (size_t o = (((size_t)sptm_rx_sz - 0x800) & ~0x7ffULL); o >= (size_t)sptm_rx_sz / 2; o -= 0x800) {
            uint8_t *p = srx + o;
            bool ok = true; for (size_t k = 0; k < 0x800; k++) if (p[k]) { ok = false; break; }
            if (!ok) continue;
            for (uint32_t s = 0; s < 16U; s++) {
                uint32_t w = 0xd4000002U | ((0x5060U + s) << 5);
                memcpy(p + s * 0x80U, &w, 4);
            }
            vctx->nopac_vbar_pa = sptm_rx_pa + o;
            vctx->nopac_vbar_va = vb + (vctx->nopac_vbar_pa - vphone_hv_g_dram_base);
            break;
        }
    }
    if (!vctx->nopac_vbar_va) fprintf(stderr, "[VMM] WARN: no free 2 KiB-aligned slot in SPTM-rx for No-PAC VBAR\n");

    if (flush_icache) {
        for (size_t i = 0; i < 5; i++) {
            if (rwt[i].buf && rwt[i].sz > 0ULL) {
                sys_icache_invalidate(rwt[i].buf, (size_t)rwt[i].sz);
            }
        }
        __asm__ volatile("dsb ish" ::: "memory");
    }
}

void vphone_hv_patch_loaded_images(
    vphone_hv_vmm_ctx_t *vctx,
    uint64_t top_of_k,
    uint64_t va_base,
    uint64_t sptm_ro,
    uint64_t sptm_rx,
    uint64_t sptm_rx_sz,
    uint64_t txm_rx,
    uint64_t txm_rx_sz,
    uint64_t txm_bx,
    uint64_t txm_bx_sz,
    uint64_t kc_rx,
    uint64_t kc_rx_sz,
    uint64_t kc_bx,
    uint64_t kc_bx_sz,
    uint64_t kc_rx_va
) {
    uint64_t db = vphone_hv_g_dram_base;
    bool ok_srx = (sptm_rx != ~0ULL && sptm_rx_sz > 0ULL && vphone_hv_valid_dram(sptm_rx, (size_t)sptm_rx_sz));
    bool ok_trx = (txm_rx != ~0ULL && txm_rx_sz > 0ULL && vphone_hv_valid_dram(txm_rx, (size_t)txm_rx_sz));
    bool ok_tbx = (txm_bx != ~0ULL && txm_bx_sz > 0ULL && vphone_hv_valid_dram(txm_bx, (size_t)txm_bx_sz));
    bool ok_krx = (kc_rx != ~0ULL && kc_rx_sz > 0ULL && vphone_hv_valid_dram(kc_rx, (size_t)kc_rx_sz));
    bool ok_kbx = (kc_bx != ~0ULL && kc_bx_sz > 0ULL && vphone_hv_valid_dram(kc_bx, (size_t)kc_bx_sz));

    if (ok_srx) (void)vphone_hv_boot_ensure_ram_writable(sptm_rx, (size_t)sptm_rx_sz);
    if (ok_trx) (void)vphone_hv_boot_ensure_ram_writable(txm_rx, (size_t)txm_rx_sz);
    if (ok_tbx) (void)vphone_hv_boot_ensure_ram_writable(txm_bx, (size_t)txm_bx_sz);
    if (ok_krx) (void)vphone_hv_boot_ensure_ram_writable(kc_rx, (size_t)kc_rx_sz);
    if (ok_kbx) (void)vphone_hv_boot_ensure_ram_writable(kc_bx, (size_t)kc_bx_sz);

    patch_images_in_buffers(
        vctx, top_of_k, va_base, sptm_ro, sptm_rx,
        ok_srx ? (vphone_hv_g_ram + (sptm_rx - db)) : NULL, sptm_rx_sz,
        ok_trx ? (vphone_hv_g_ram + (txm_rx - db))  : NULL, txm_rx_sz,
        ok_tbx ? (vphone_hv_g_ram + (txm_bx - db))  : NULL, txm_bx_sz,
        ok_krx ? (vphone_hv_g_ram + (kc_rx - db))   : NULL, kc_rx_sz,
        ok_kbx ? (vphone_hv_g_ram + (kc_bx - db))   : NULL, kc_bx_sz,
        kc_rx_va,
        true
    );
}

static uint8_t *load_fw_candidates(const char *const *names, size_t *sz) {
    for (size_t i = 0; names[i] != NULL; i++) {
        char p[1024];
        snprintf(p, sizeof(p), "%s/%s", vphone_hv_g_fw_dir, names[i]);
        if (access(p, R_OK) == 0) return vphone_fw_load_raw_or_im4p(p, sz);
    }
    fprintf(stderr, "[VMM] Missing firmware in %s: %s\n", vphone_hv_g_fw_dir, names[0] ? names[0] : "-");
    return NULL;
}

/* An optional image: an absent file is not an error, so nothing is logged. */
static uint8_t *load_optional_fw(const char *const *names, size_t *sz) {
    *sz = 0;
    for (size_t i = 0; names[i] != NULL; i++) {
        char p[1024];
        snprintf(p, sizeof(p), "%s/%s", vphone_hv_g_fw_dir, names[i]);
        if (access(p, R_OK) == 0) return vphone_fw_load_raw_or_im4p(p, sz);
    }
    return NULL;
}

/* Forward the System volume's root hash as iBoot does. Without it a sealed
 * volume (the Minimal preset) cannot boot: APFS refuses its live file system.
 * The hash is the `isys` payload Preboot holds, a 16-byte header whose last
 * word is the hash length, then the hash. APFS reads it from
 * /chosen/system-volume-auth-blob and mounts the root snapshot named in
 * /chosen/root-snapshot-name, which the restore names after the hash. */
static void forward_system_volume_root_hash(vphone_dt_node_t *chosen) {
    static const char *const k_rh_names[] = { "root_hash.raw", "root_hash.im4p", "root_hash.img4", NULL };
    static const char k_snapshot_prefix[] = "com.apple.os.update-";
    size_t rh_sz = 0;
    uint8_t *rh = load_optional_fw(k_rh_names, &rh_sz);
    if (!rh) return;
    uint32_t hash_len = 0;
    if (rh_sz >= 16U) memcpy(&hash_len, rh + 12, sizeof(hash_len));
    if (rh_sz < 16U || rh_sz > 0x10000U || hash_len == 0U || hash_len > 64U || 16U + (size_t)hash_len > rh_sz) {
        fprintf(stderr, "[VMM] Ignoring malformed system volume root hash (%zu bytes)\n", rh_sz);
        free(rh);
        return;
    }
    char name[sizeof(k_snapshot_prefix) + 2U * 64U];
    static const char k_hex[] = "0123456789ABCDEF";
    size_t n = sizeof(k_snapshot_prefix) - 1U;
    memcpy(name, k_snapshot_prefix, n);
    for (uint32_t i = 0; i < hash_len; i++) {
        name[n++] = k_hex[rh[16U + i] >> 4];
        name[n++] = k_hex[rh[16U + i] & 0xFU];
    }
    name[n++] = '\0';
    vphone_dt_set_prop(chosen, "system-volume-auth-blob", rh, (uint32_t)rh_sz);
    vphone_dt_set_prop(chosen, "root-snapshot-name", name, (uint32_t)n);
    free(rh);
}

static bool advance_seg(uint64_t *cur, uint64_t sz, uint64_t *out_pa) {
    uint64_t pa = *cur;
    if (!vphone_hv_valid_dram(pa, (size_t)sz)) {
        fprintf(stderr, "[VMM] Firmware segment exceeds DRAM: pa=0x%llx sz=0x%llx dram=0x%llx\n",
                (unsigned long long)pa, (unsigned long long)sz, (unsigned long long)vphone_hv_g_dram_size);
        return false;
    }
    *cur += sz;
    *out_pa = pa;
    return true;
}

static void copy_seg_to_ram(uint64_t pa, const uint8_t *raw, size_t rlen, uint64_t off, uint64_t sz) {
    if (sz && off < rlen) {
        size_t copy_len = (off + sz <= rlen) ? (size_t)sz : (rlen - (size_t)off);
        memcpy(vphone_hv_g_ram + (pa - vphone_hv_g_dram_base), raw + off, copy_len);
    }
}

static uint8_t *alloc_seg_buf(const uint8_t *raw, size_t rlen, uint64_t off, uint64_t sz) {
    if (sz == 0ULL) return NULL;
    uint8_t *buf = calloc(1U, (size_t)sz);
    if (!buf) return NULL;
    if (off < rlen) {
        size_t copy_len = (off + sz <= rlen) ? (size_t)sz : (rlen - (size_t)off);
        memcpy(buf, raw + off, copy_len);
    }
    return buf;
}

bool vphone_hv_boot_load_dfu_rom(vphone_hv_vmm_ctx_t *vctx, uint64_t *out_entry_pa, uint64_t *out_ba_pa,
                                 char *err_buf, size_t err_cap) {
    if (!vphone_hv_g_rom_path || !vphone_hv_g_rom_path[0]) {
        vphone_hv_set_err(err_buf, err_cap, "dfu_mode requires rom_path");
        return false;
    }
    int rom_fd = open(vphone_hv_g_rom_path, O_RDONLY);
    if (rom_fd < 0) {
        vphone_hv_set_err(err_buf, err_cap, "failed to open boot ROM image");
        return false;
    }
    struct stat st;
    if (fstat(rom_fd, &st) != 0 || st.st_size <= 0 || (uint64_t)st.st_size > VPHONE_ROM_SIZE) {
        close(rom_fd);
        vphone_hv_set_err(err_buf, err_cap, "invalid boot ROM image size");
        return false;
    }
    vphone_hv_g_rom = mmap(NULL, VPHONE_ROM_SIZE, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (vphone_hv_g_rom == MAP_FAILED) {
        vphone_hv_g_rom = NULL;
        close(rom_fd);
        vphone_hv_set_err(err_buf, err_cap, "failed to allocate ROM aperture");
        return false;
    }
    size_t want = (size_t)st.st_size, got = 0;
    while (got < want) {
        ssize_t r = read(rom_fd, vphone_hv_g_rom + got, want - got);
        if (r <= 0) {
            if (r < 0 && errno == EINTR) continue;
            close(rom_fd);
            vphone_hv_set_err(err_buf, err_cap, "failed to read boot ROM image");
            return false;
        }
        got += (size_t)r;
    }
    close(rom_fd);
    sys_icache_invalidate(vphone_hv_g_rom, VPHONE_ROM_SIZE);

    if (hv_vm_map(vphone_hv_g_rom, VPHONE_ROM_BASE, VPHONE_ROM_SIZE, HV_MEMORY_READ | HV_MEMORY_EXEC) != HV_SUCCESS) {
        vphone_hv_set_err(err_buf, err_cap, "hv_vm_map(ROM) failed");
        return false;
    }

    vphone_hv_populate_platform_cfg();
    vphone_hv_mmio_init_dfu_blks();
    memset(vctx, 0, sizeof(*vctx));
    atomic_store_explicit(&vphone_hv_g_sptm_rewritten, 0, memory_order_release);
    *out_entry_pa = VPHONE_ROM_BASE;
    *out_ba_pa = 0ULL;
    return true;
}

/* ==================== Rosetta-Style Persistent AOT Firmware Cache ==================== */

#define VPHONE_AOT_MAGIC     0x313030544f415056ULL /* "VPAOT001" */
#define VPHONE_AOT_ABI_VER   1U
#define VPHONE_AOT_RO_COUNT  7U
#define VPHONE_AOT_MUT_COUNT 9U

typedef struct {
    uint64_t magic;
    uint32_t abi_ver;
    uint32_t hw_mask;
    uint64_t dram_base;
    uint64_t dt_slot;
    uint64_t rd_slot;
    uint64_t entry_pa;
    uint64_t ba_pa;
    uint64_t sep_stage;
    uint64_t top_of_k;
    uint64_t rd_pa;
    uint64_t tc_sz;
    uint64_t dt_pa;
    vphone_macho_layout_t sm, tm, km;
    uint64_t txm_ro, txm_rx, txm_bx, tc_pa;
    uint64_t kc_rx, kc_bx, kc_ro, kc_rs;
    uint64_t sptm_ro, sptm_rx, sptm_rw, sptm_le;
    uint64_t txm_rw, txm_le, kc_rw, kc_le;
    vphone_hv_vmm_ctx_t vctx;
    uint32_t s3_desc_cnt;
    uint32_t _pad0;
    uint32_t s3_descs[MAX_S3_DESCS];
    aot_ro_desc_t ro[VPHONE_AOT_RO_COUNT];
    struct {
        uint64_t gpa;
        uint64_t len;
        uint64_t mut_off;
    } mut[VPHONE_AOT_MUT_COUNT];
    uint64_t mut_file_size;
} vphone_aot_manifest_t;

static uint32_t aot_current_hw_mask(void) {
    return (vphone_hv_g_has_dbg45    ? (1U << 0) : 0U) |
           (vphone_hv_g_has_csv2_2   ? (1U << 1) : 0U) |
           (vphone_hv_g_has_amair    ? (1U << 2) : 0U) |
           (vphone_hv_g_has_afsr0    ? (1U << 3) : 0U) |
           (vphone_hv_g_has_mdccint  ? (1U << 4) : 0U) |
           (vphone_hv_g_has_scxtnum0 ? (1U << 5) : 0U) |
           (vphone_hv_g_has_scxtnum1 ? (1U << 6) : 0U);
}

static bool resolve_fw_candidate(const char *const *names, char *out_path, size_t cap) {
    for (size_t i = 0; names[i] != NULL; i++) {
        int n = snprintf(out_path, cap, "%s/%s", vphone_hv_g_fw_dir, names[i]);
        if (n > 0 && (size_t)n < cap && access(out_path, R_OK) == 0) return true;
    }
    return false;
}

static bool sha256_update_file(CC_SHA256_CTX *ctx, const char *path) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0) {
        close(fd);
        return false;
    }
    uint64_t fsz = (uint64_t)st.st_size;
    CC_SHA256_Update(ctx, &fsz, sizeof(fsz));
    if (fsz > 0ULL) {
        void *m = mmap(NULL, (size_t)fsz, PROT_READ, MAP_PRIVATE, fd, 0);
        if (m != MAP_FAILED) {
            const uint8_t *p = (const uint8_t *)m;
            size_t rem = (size_t)fsz;
            while (rem > 0) {
                CC_LONG chunk = (rem > (size_t)0x40000000U) ? (CC_LONG)0x40000000U : (CC_LONG)rem;
                CC_SHA256_Update(ctx, p, chunk);
                p += chunk;
                rem -= (size_t)chunk;
            }
            munmap(m, (size_t)fsz);
        } else {
            uint8_t buf[65536];
            uint64_t got = 0;
            while (got < fsz) {
                ssize_t r = read(fd, buf, sizeof(buf));
                if (r < 0) { if (errno == EINTR) continue; close(fd); return false; }
                if (r == 0) break;
                CC_SHA256_Update(ctx, buf, (CC_LONG)r);
                got += (uint64_t)r;
            }
            if (got != fsz) { close(fd); return false; }
        }
    }
    close(fd);
    return true;
}

static bool aot_compute_key(const char *sptm_p, const char *txm_p, const char *kc_p, const char *tc_p,
                            uint64_t dram_base, uint64_t dt_slot, uint64_t rd_slot, char out_hex[65]) {
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    uint64_t magic = VPHONE_AOT_MAGIC;
    uint32_t ver = VPHONE_AOT_ABI_VER;
    uint32_t hw_mask = aot_current_hw_mask();
    CC_SHA256_Update(&ctx, &magic, sizeof(magic));
    CC_SHA256_Update(&ctx, &ver, sizeof(ver));
    CC_SHA256_Update(&ctx, &hw_mask, sizeof(hw_mask));
    CC_SHA256_Update(&ctx, &dram_base, sizeof(dram_base));
    CC_SHA256_Update(&ctx, &dt_slot, sizeof(dt_slot));
    CC_SHA256_Update(&ctx, &rd_slot, sizeof(rd_slot));
    if (!sha256_update_file(&ctx, sptm_p) ||
        !sha256_update_file(&ctx, txm_p) ||
        !sha256_update_file(&ctx, kc_p) ||
        !sha256_update_file(&ctx, tc_p)) {
        return false;
    }
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &ctx);
    static const char hex[] = "0123456789abcdef";
    for (size_t i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        out_hex[i * 2]     = hex[(digest[i] >> 4) & 0xfU];
        out_hex[i * 2 + 1] = hex[digest[i] & 0xfU];
    }
    out_hex[64] = '\0';
    return true;
}

static bool write_fd_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t done = 0;
    while (done < len) {
        ssize_t w = write(fd, p + done, len - done);
        if (w < 0) { if (errno == EINTR) continue; return false; }
        done += (size_t)w;
    }
    return true;
}

static bool aot_try_load(int dir_fd, const char key_hex[65], uint64_t dram_base,
                         uint64_t dt_slot, uint64_t rd_slot, vphone_aot_manifest_t *out_man) {
    if (dir_fd < 0 || !key_hex[0]) return false;
    char aot_name[80], mut_name[80];
    snprintf(aot_name, sizeof(aot_name), "%s.aot", key_hex);
    snprintf(mut_name, sizeof(mut_name), "%s.mut", key_hex);

    int afd = openat(dir_fd, aot_name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (afd < 0) return false;
    struct stat ast;
    if (fstat(afd, &ast) != 0 || !S_ISREG(ast.st_mode) || ast.st_uid != getuid() ||
        ast.st_nlink != 1 || (uint64_t)ast.st_size != sizeof(*out_man)) {
        close(afd);
        return false;
    }
    size_t got = 0;
    uint8_t *mp = (uint8_t *)out_man;
    while (got < sizeof(*out_man)) {
        ssize_t r = read(afd, mp + got, sizeof(*out_man) - got);
        if (r <= 0) { if (r < 0 && errno == EINTR) continue; close(afd); return false; }
        got += (size_t)r;
    }
    close(afd);

    if (out_man->magic != VPHONE_AOT_MAGIC ||
        out_man->abi_ver != VPHONE_AOT_ABI_VER ||
        out_man->hw_mask != aot_current_hw_mask() ||
        out_man->dram_base != dram_base ||
        out_man->dt_slot != dt_slot ||
        out_man->rd_slot != rd_slot ||
        out_man->s3_desc_cnt > MAX_S3_DESCS ||
        !vphone_hv_valid_dram(out_man->ba_pa, 0x4000ULL) ||
        !vphone_hv_valid_dram(out_man->sep_stage, 0x400000ULL) ||
        (rd_slot > 0ULL && !vphone_hv_valid_dram(out_man->rd_pa, (size_t)rd_slot))) {
        return false;
    }

    int mfd = -1;
    void *mut_map = NULL;
    if (out_man->mut_file_size > 0ULL) {
        mfd = openat(dir_fd, mut_name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
        if (mfd < 0) return false;
        struct stat mst;
        if (fstat(mfd, &mst) != 0 || !S_ISREG(mst.st_mode) || mst.st_uid != getuid() ||
            mst.st_nlink != 1 || (uint64_t)mst.st_size != out_man->mut_file_size) {
            close(mfd);
            return false;
        }
        mut_map = mmap(NULL, (size_t)out_man->mut_file_size, PROT_READ, MAP_PRIVATE, mfd, 0);
        close(mfd);
        if (mut_map == MAP_FAILED) return false;
    }

    /* Validate all 7 RO segment files before modifying vphone_hv_g_ram. */
    int seg_fds[VPHONE_AOT_RO_COUNT];
    for (uint32_t i = 0; i < VPHONE_AOT_RO_COUNT; i++) seg_fds[i] = -1;
    bool all_ok = true;
    for (uint32_t i = 0; i < VPHONE_AOT_RO_COUNT; i++) {
        const aot_ro_desc_t *r = &out_man->ro[i];
        if (r->head_len > 0ULL &&
            (!vphone_hv_valid_dram(r->gpa, (size_t)r->head_len) ||
             r->head_mut_off + r->head_len > out_man->mut_file_size)) { all_ok = false; break; }
        if (r->tail_len > 0ULL &&
            (!vphone_hv_valid_dram(r->tail_pa, (size_t)r->tail_len) ||
             r->tail_mut_off + r->tail_len > out_man->mut_file_size)) { all_ok = false; break; }
        if (r->al_len > 0ULL) {
            if (!r->seg_fname[0] || !vphone_hv_valid_dram(r->al_start, (size_t)r->al_len)) {
                all_ok = false; break;
            }
            int sfd = openat(dir_fd, r->seg_fname, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
            if (sfd < 0) { all_ok = false; break; }
            struct stat sst;
            if (fstat(sfd, &sst) != 0 || !S_ISREG(sst.st_mode) || sst.st_uid != getuid() ||
                sst.st_nlink != 1 || (uint64_t)sst.st_size != r->al_len) {
                close(sfd);
                all_ok = false;
                break;
            }
            seg_fds[i] = sfd;
        }
    }
    for (uint32_t i = 0; i < VPHONE_AOT_MUT_COUNT && all_ok; i++) {
        uint64_t len = out_man->mut[i].len;
        if (len > 0ULL) {
            if (!vphone_hv_valid_dram(out_man->mut[i].gpa, (size_t)len) ||
                out_man->mut[i].mut_off + len > out_man->mut_file_size) {
                all_ok = false;
            }
        }
    }
    if (!all_ok) {
        for (uint32_t i = 0; i < VPHONE_AOT_RO_COUNT; i++) if (seg_fds[i] >= 0) close(seg_fds[i]);
        if (mut_map) munmap(mut_map, (size_t)out_man->mut_file_size);
        return false;
    }

    /* Fast-path populate DRAM: mmap all 7 .seg files + memcpy mutable segments from .mut. */
    const uint8_t *mb = (const uint8_t *)mut_map;
    for (uint32_t i = 0; i < VPHONE_AOT_MUT_COUNT; i++) {
        uint64_t len = out_man->mut[i].len;
        if (len > 0ULL) {
            memcpy(vphone_hv_g_ram + (out_man->mut[i].gpa - dram_base),
                   mb + out_man->mut[i].mut_off, (size_t)len);
        }
    }
    bool map_ok = true;
    for (uint32_t i = 0; i < VPHONE_AOT_RO_COUNT; i++) {
        const aot_ro_desc_t *r = &out_man->ro[i];
        if (r->head_len > 0ULL) {
            memcpy(vphone_hv_g_ram + (r->gpa - dram_base), mb + r->head_mut_off, (size_t)r->head_len);
        }
        if (r->al_len > 0ULL) {
            if (!map_cached_ro_fd(seg_fds[i], r->al_start, r->al_len)) map_ok = false;
            close(seg_fds[i]);
            seg_fds[i] = -1;
        }
        if (r->tail_len > 0ULL) {
            memcpy(vphone_hv_g_ram + (r->tail_pa - dram_base), mb + r->tail_mut_off, (size_t)r->tail_len);
        }
    }
    for (uint32_t i = 0; i < VPHONE_AOT_RO_COUNT; i++) if (seg_fds[i] >= 0) close(seg_fds[i]);
    if (mut_map) munmap(mut_map, (size_t)out_man->mut_file_size);
    if (!map_ok) {
        vphone_hv_boot_reset_ro_cache();
        return false;
    }
    if (out_man->tm.bx_sz) sys_icache_invalidate(vphone_hv_g_ram + (out_man->txm_bx - dram_base), (size_t)out_man->tm.bx_sz);
    if (out_man->km.bx_sz) sys_icache_invalidate(vphone_hv_g_ram + (out_man->kc_bx - dram_base), (size_t)out_man->km.bx_sz);
    return true;
}

static void aot_save(int dir_fd, const char key_hex[65], vphone_aot_manifest_t *man) {
    if (dir_fd < 0 || !key_hex[0]) return;
    uint64_t db = man->dram_base;
    char aot_name[80], mut_name[80], aot_tmp[112], mut_tmp[112];
    snprintf(aot_name, sizeof(aot_name), "%s.aot", key_hex);
    snprintf(mut_name, sizeof(mut_name), "%s.mut", key_hex);
    snprintf(mut_tmp, sizeof(mut_tmp), ".mut.%s.%u.%u", key_hex, (unsigned)getpid(), arc4random());
    snprintf(aot_tmp, sizeof(aot_tmp), ".aot.%s.%u.%u", key_hex, (unsigned)getpid(), arc4random());

    /* Stream all mutable segments + unaligned RO heads/tails into .mut first. */
    int mfd = openat(dir_fd, mut_tmp, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0400);
    if (mfd < 0) return;
    uint64_t off = 0ULL;
    bool ok = true;
    for (uint32_t i = 0; i < VPHONE_AOT_MUT_COUNT && ok; i++) {
        man->mut[i].mut_off = off;
        if (man->mut[i].len > 0ULL) {
            ok = write_fd_all(mfd, vphone_hv_g_ram + (man->mut[i].gpa - db), (size_t)man->mut[i].len);
            off += man->mut[i].len;
        }
    }
    for (uint32_t i = 0; i < VPHONE_AOT_RO_COUNT && ok; i++) {
        if (man->ro[i].head_len > 0ULL) {
            man->ro[i].head_mut_off = off;
            ok = write_fd_all(mfd, vphone_hv_g_ram + (man->ro[i].gpa - db), (size_t)man->ro[i].head_len);
            off += man->ro[i].head_len;
        }
        if (ok && man->ro[i].tail_len > 0ULL) {
            man->ro[i].tail_mut_off = off;
            ok = write_fd_all(mfd, vphone_hv_g_ram + (man->ro[i].tail_pa - db), (size_t)man->ro[i].tail_len);
            off += man->ro[i].tail_len;
        }
    }
    man->mut_file_size = off;
    if (ok) {
        (void)fchmod(mfd, 0400);
        if (renameat(dir_fd, mut_tmp, dir_fd, mut_name) != 0) ok = false;
    }
    if (!ok) (void)unlinkat(dir_fd, mut_tmp, 0);
    close(mfd);
    if (!ok) return;

    int afd = openat(dir_fd, aot_tmp, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0400);
    if (afd < 0) return;
    bool aok = write_fd_all(afd, man, sizeof(*man));
    if (aok) {
        (void)fchmod(afd, 0400);
        if (renameat(dir_fd, aot_tmp, dir_fd, aot_name) != 0) aok = false;
    }
    if (!aok) (void)unlinkat(dir_fd, aot_tmp, 0);
    close(afd);
}

bool vphone_hv_boot_load_direct_fw(vphone_hv_vmm_ctx_t *vctx, uint64_t *out_entry_pa, uint64_t *out_ba_pa,
                                   uint64_t *out_sep_stage, char *err_buf, size_t err_cap) {
    static const char *const k_sptm_names[] = { "sptm.raw", "sptm.im4p", "sptm.img4", NULL };
    static const char *const k_txm_names[]  = { "txm.raw", "txm.im4p", "txm.img4", NULL };
    static const char *const k_kc_names[]   = { "kc.raw", "kc.im4p", "kernelcache.img4", "kernelcache.im4p", "kernelcache", NULL };
    static const char *const k_dt_names[]   = { "dt.raw", "dt.im4p", "devicetree.img4", "DeviceTree.im4p", "DeviceTree.img4", NULL };
    static const char *const k_tc_names[]   = { "trustcache.raw", "trustcache.im4p", "trustcache.img4", "StaticTrustCache.im4p", "StaticTrustCache.img4", NULL };
    static const char *const k_rd_names[]   = { "ramdisk.raw", "ramdisk.im4p", "ramdisk.img4", NULL };

    vphone_hv_boot_reset_ro_cache();
    vphone_hv_populate_platform_cfg();
    vphone_hv_g_aot_cache_hit = false;
    vphone_hv_g_s3_desc_cnt = 0U;

    uint64_t db = vphone_hv_g_dram_base;
    size_t dt_sz = 0, rd_sz_raw = 0;
    uint8_t *dt_raw = load_fw_candidates(k_dt_names, &dt_sz);
    uint8_t *rd_raw = vphone_hv_g_boot_disk ? NULL : load_fw_candidates(k_rd_names, &rd_sz_raw);
    if (!dt_raw || (!vphone_hv_g_boot_disk && !rd_raw)) {
        free(dt_raw); free(rd_raw);
        malloc_zone_pressure_relief(NULL, 0);
        vphone_hv_set_err(err_buf, err_cap, "missing required firmware images in fw_dir");
        return false;
    }

    uint64_t dt_slot = VPHONE_ALIGN16K((uint64_t)dt_sz + 0x40000ULL);
    uint64_t rd_slot = (!vphone_hv_g_boot_disk && rd_raw) ? VPHONE_ALIGN16K((uint64_t)rd_sz_raw) : 0ULL;

    char sptm_p[1024], txm_p[1024], kc_p[1024], tc_p[1024];
    char aot_key[65] = {0};
    int cache_dfd = open_ro_cache_dir();
    bool have_aot_key = false;
    if (!vphone_hv_g_no_aot_cache && cache_dfd >= 0 &&
        resolve_fw_candidate(k_sptm_names, sptm_p, sizeof(sptm_p)) &&
        resolve_fw_candidate(k_txm_names, txm_p, sizeof(txm_p)) &&
        resolve_fw_candidate(k_kc_names, kc_p, sizeof(kc_p)) &&
        resolve_fw_candidate(k_tc_names, tc_p, sizeof(tc_p))) {
        have_aot_key = aot_compute_key(sptm_p, txm_p, kc_p, tc_p, db, dt_slot, rd_slot, aot_key);
    }

    vphone_macho_layout_t sm, tm, km;
    uint64_t txm_ro = 0, txm_rx = 0, txm_bx = 0, kc_rx = 0, kc_bx = 0, kc_ro = 0, kc_rs = 0;
    uint64_t sptm_ro = 0, sptm_rx = 0, sptm_rw = 0, sptm_le = 0, txm_rw = 0, txm_le = 0, kc_rw = 0, kc_le = 0, rd_pa = 0;
    uint64_t tc_pa = 0, tc_sz = 0, dt_pa = 0, ba_pa = 0, sep_stage = 0, top_of_k = 0;
    uint64_t elog_pa = db + 0x02000000ULL;

    vphone_aot_manifest_t aot_man;
    bool aot_hit = have_aot_key && aot_try_load(cache_dfd, aot_key, db, dt_slot, rd_slot, &aot_man);
    if (aot_hit) {
        if (cache_dfd >= 0) close(cache_dfd);
        sm = aot_man.sm; tm = aot_man.tm; km = aot_man.km;
        txm_ro = aot_man.txm_ro; txm_rx = aot_man.txm_rx; txm_bx = aot_man.txm_bx;
        tc_pa = aot_man.tc_pa; tc_sz = aot_man.tc_sz;
        kc_rx = aot_man.kc_rx; kc_bx = aot_man.kc_bx; kc_ro = aot_man.kc_ro; kc_rs = aot_man.kc_rs;
        dt_pa = aot_man.dt_pa;
        sptm_ro = aot_man.sptm_ro; sptm_rx = aot_man.sptm_rx; sptm_rw = aot_man.sptm_rw; sptm_le = aot_man.sptm_le;
        txm_rw = aot_man.txm_rw; txm_le = aot_man.txm_le; kc_rw = aot_man.kc_rw; kc_le = aot_man.kc_le;
        rd_pa = aot_man.rd_pa; ba_pa = aot_man.ba_pa; sep_stage = aot_man.sep_stage; top_of_k = aot_man.top_of_k;
        *vctx = aot_man.vctx;
        vphone_hv_g_s3_desc_cnt = aot_man.s3_desc_cnt;
        memcpy(vphone_hv_g_s3_descs, aot_man.s3_descs, sizeof(vphone_hv_g_s3_descs));
        if (!vphone_hv_g_boot_disk && rd_raw) {
            memcpy(vphone_hv_g_ram + (rd_pa - db), rd_raw, rd_sz_raw);
        }
        free(rd_raw); rd_raw = NULL;
        __asm__ volatile("dsb ish" ::: "memory");
        atomic_store_explicit(&vphone_hv_g_sptm_rewritten, 1, memory_order_release);
        vphone_hv_g_aot_cache_hit = true;
    } else {
        size_t sptm_sz = 0, txm_sz = 0, kc_sz = 0, tc_sz_raw = 0;
        uint8_t *sptm_raw = load_fw_candidates(k_sptm_names, &sptm_sz),
                *txm_raw  = load_fw_candidates(k_txm_names, &txm_sz),
                *kc_raw   = load_fw_candidates(k_kc_names, &kc_sz),
                *tc_raw   = load_fw_candidates(k_tc_names, &tc_sz_raw);
        if (!sptm_raw || !txm_raw || !kc_raw || !tc_raw) {
            if (cache_dfd >= 0) close(cache_dfd);
            free(sptm_raw); free(txm_raw); free(kc_raw); free(dt_raw); free(tc_raw); free(rd_raw);
            malloc_zone_pressure_relief(NULL, 0);
            vphone_hv_set_err(err_buf, err_cap, "missing required firmware images in fw_dir");
            return false;
        }
        if (!vphone_fw_parse_macho(sptm_raw, sptm_sz, &sm) ||
            !vphone_fw_parse_macho(txm_raw, txm_sz, &tm) ||
            !vphone_fw_parse_macho(kc_raw, kc_sz, &km)) {
            fprintf(stderr, "[VMM] Mach-O parse failed (sptm=%zu txm=%zu kc=%zu)\n", sptm_sz, txm_sz, kc_sz);
            if (cache_dfd >= 0) close(cache_dfd);
            free(sptm_raw); free(txm_raw); free(kc_raw); free(dt_raw); free(tc_raw); free(rd_raw);
            malloc_zone_pressure_relief(NULL, 0);
            vphone_hv_set_err(err_buf, err_cap, "Mach-O parse failed for sptm/txm/kernelcache");
            return false;
        }

        uint64_t cur = db + 0x04000000ULL;
        tc_sz = VPHONE_ALIGN16K(8ULL + (uint64_t)tc_sz_raw);

        bool seg_ok = advance_seg(&cur, tm.ro_sz, &txm_ro) &&
                      advance_seg(&cur, tm.rx_sz, &txm_rx) &&
                      advance_seg(&cur, tm.bx_sz, &txm_bx) &&
                      (tc_sz >= 8ULL + (uint64_t)tc_sz_raw) &&
                      advance_seg(&cur, tc_sz, &tc_pa) &&
                      advance_seg(&cur, km.rx_sz, &kc_rx) &&
                      advance_seg(&cur, km.bx_sz, &kc_bx) &&
                      advance_seg(&cur, km.ro_sz, &kc_ro) &&
                      advance_seg(&cur, km.rs_sz, &kc_rs) &&
                      advance_seg(&cur, dt_slot, &dt_pa) &&
                      advance_seg(&cur, sm.ro_sz, &sptm_ro) &&
                      advance_seg(&cur, sm.rx_sz, &sptm_rx) &&
                      advance_seg(&cur, sm.rw_sz, &sptm_rw) &&
                      advance_seg(&cur, sm.le_sz, &sptm_le) &&
                      advance_seg(&cur, tm.rw_sz, &txm_rw) &&
                      advance_seg(&cur, tm.le_sz, &txm_le) &&
                      advance_seg(&cur, km.rw_sz, &kc_rw) &&
                      advance_seg(&cur, km.le_sz, &kc_le);
        if (seg_ok && !vphone_hv_g_boot_disk && rd_raw) {
            seg_ok = advance_seg(&cur, rd_slot, &rd_pa);
        }
        ba_pa = cur;
        sep_stage = cur + 0x4000ULL;
        top_of_k = sep_stage + 0x400000ULL;
        if (!seg_ok || !vphone_hv_valid_dram(ba_pa, 0x4000ULL) || !vphone_hv_valid_dram(sep_stage, 0x400000ULL)) {
            if (cache_dfd >= 0) close(cache_dfd);
            free(sptm_raw); free(txm_raw); free(kc_raw); free(dt_raw); free(tc_raw); free(rd_raw);
            malloc_zone_pressure_relief(NULL, 0);
            vphone_hv_set_err(err_buf, err_cap, "firmware layout exceeds guest DRAM");
            return false;
        }

        /* Write mutable / boot-reclaimable segments directly to guest DRAM. */
        copy_seg_to_ram(txm_bx,  txm_raw,  txm_sz,  tm.bx_off, tm.bx_sz);
        copy_seg_to_ram(kc_bx,   kc_raw,   kc_sz,   km.bx_off, km.bx_sz);
        copy_seg_to_ram(kc_rs,   kc_raw,   kc_sz,   km.rs_off, km.rs_sz);
        copy_seg_to_ram(sptm_rw, sptm_raw, sptm_sz, sm.rw_off, sm.rw_sz);
        copy_seg_to_ram(sptm_le, sptm_raw, sptm_sz, sm.le_off, sm.le_sz);
        copy_seg_to_ram(txm_rw,  txm_raw,  txm_sz,  tm.rw_off, tm.rw_sz);
        copy_seg_to_ram(txm_le,  txm_raw,  txm_sz,  tm.le_off, tm.le_sz);
        copy_seg_to_ram(kc_rw,   kc_raw,   kc_sz,   km.rw_off, km.rw_sz);
        copy_seg_to_ram(kc_le,   kc_raw,   kc_sz,   km.le_off, km.le_sz);
        if (!vphone_hv_g_boot_disk && rd_raw) {
            memcpy(vphone_hv_g_ram + (rd_pa - db), rd_raw, rd_sz_raw);
        }

        /* Stage immutable read-only/exec segments in temporary buffers and free raw images immediately. */
        free(rd_raw); rd_raw = NULL;
        uint8_t *txm_ro_buf  = alloc_seg_buf(txm_raw,  txm_sz,  tm.ro_off, tm.ro_sz);
        uint8_t *txm_rx_buf  = alloc_seg_buf(txm_raw,  txm_sz,  tm.rx_off, tm.rx_sz);
        free(txm_raw); txm_raw = NULL;
        uint8_t *tc_buf      = tc_sz ? calloc(1U, (size_t)tc_sz) : NULL;
        if (tc_buf) {
            uint32_t tc_hdr[2] = { 1U, 8U };
            memcpy(tc_buf, tc_hdr, sizeof(tc_hdr));
            memcpy(tc_buf + 8, tc_raw, tc_sz_raw);
        }
        free(tc_raw); tc_raw = NULL;
        uint8_t *kc_rx_buf   = alloc_seg_buf(kc_raw,   kc_sz,   km.rx_off, km.rx_sz);
        uint8_t *kc_ro_buf   = alloc_seg_buf(kc_raw,   kc_sz,   km.ro_off, km.ro_sz);
        free(kc_raw); kc_raw = NULL;
        uint8_t *sptm_ro_buf = alloc_seg_buf(sptm_raw, sptm_sz, sm.ro_off, sm.ro_sz);
        uint8_t *sptm_rx_buf = alloc_seg_buf(sptm_raw, sptm_sz, sm.rx_off, sm.rx_sz);
        free(sptm_raw); sptm_raw = NULL;

        if ((tm.ro_sz && !txm_ro_buf) || (tm.rx_sz && !txm_rx_buf) || (tc_sz && !tc_buf) ||
            (km.rx_sz && !kc_rx_buf) || (km.ro_sz && !kc_ro_buf) ||
            (sm.ro_sz && !sptm_ro_buf) || (sm.rx_sz && !sptm_rx_buf)) {
            if (cache_dfd >= 0) close(cache_dfd);
            free(txm_ro_buf); free(txm_rx_buf); free(tc_buf);
            free(kc_rx_buf); free(kc_ro_buf); free(sptm_ro_buf); free(sptm_rx_buf); free(dt_raw);
            malloc_zone_pressure_relief(NULL, 0);
            vphone_hv_set_err(err_buf, err_cap, "out of memory staging firmware segments");
            return false;
        }

        patch_images_in_buffers(
            vctx, top_of_k, 0xfffffe0000000000ULL, sptm_ro, sptm_rx,
            sptm_rx_buf, sm.rx_sz, txm_rx_buf, tm.rx_sz,
            tm.bx_sz ? (vphone_hv_g_ram + (txm_bx - db)) : NULL, tm.bx_sz,
            kc_rx_buf, km.rx_sz,
            km.bx_sz ? (vphone_hv_g_ram + (kc_bx - db)) : NULL, km.bx_sz,
            km.virt_base + km.rx_off, false
        );
        if (tm.bx_sz) sys_icache_invalidate(vphone_hv_g_ram + (txm_bx - db), (size_t)tm.bx_sz);
        if (km.bx_sz) sys_icache_invalidate(vphone_hv_g_ram + (kc_bx - db), (size_t)km.bx_sz);

        /* Map immutable segments in strictly ascending GPA order via host-wide RO cache. */
        memset(&aot_man, 0, sizeof(aot_man));
        bool all_ro_cached = true;
        stage_ro_segment(cache_dfd, txm_ro,  txm_ro_buf,  tm.ro_sz, &aot_man.ro[0], &all_ro_cached); free(txm_ro_buf);
        stage_ro_segment(cache_dfd, txm_rx,  txm_rx_buf,  tm.rx_sz, &aot_man.ro[1], &all_ro_cached); free(txm_rx_buf);
        stage_ro_segment(cache_dfd, tc_pa,   tc_buf,      tc_sz,    &aot_man.ro[2], &all_ro_cached); free(tc_buf);
        stage_ro_segment(cache_dfd, kc_rx,   kc_rx_buf,   km.rx_sz, &aot_man.ro[3], &all_ro_cached); free(kc_rx_buf);
        stage_ro_segment(cache_dfd, kc_ro,   kc_ro_buf,   km.ro_sz, &aot_man.ro[4], &all_ro_cached); free(kc_ro_buf);
        stage_ro_segment(cache_dfd, sptm_ro, sptm_ro_buf, sm.ro_sz, &aot_man.ro[5], &all_ro_cached); free(sptm_ro_buf);
        stage_ro_segment(cache_dfd, sptm_rx, sptm_rx_buf, sm.rx_sz, &aot_man.ro[6], &all_ro_cached); free(sptm_rx_buf);

        if (have_aot_key && all_ro_cached && cache_dfd >= 0) {
            aot_man.magic = VPHONE_AOT_MAGIC;
            aot_man.abi_ver = VPHONE_AOT_ABI_VER;
            aot_man.hw_mask = aot_current_hw_mask();
            aot_man.dram_base = db;
            aot_man.dt_slot = dt_slot;
            aot_man.rd_slot = rd_slot;
            aot_man.entry_pa = sptm_ro + (sm.entry_va - sm.virt_base);
            aot_man.ba_pa = ba_pa;
            aot_man.sep_stage = sep_stage;
            aot_man.top_of_k = top_of_k;
            aot_man.rd_pa = rd_pa;
            aot_man.tc_sz = tc_sz;
            aot_man.dt_pa = dt_pa;
            aot_man.sm = sm; aot_man.tm = tm; aot_man.km = km;
            aot_man.txm_ro = txm_ro; aot_man.txm_rx = txm_rx; aot_man.txm_bx = txm_bx; aot_man.tc_pa = tc_pa;
            aot_man.kc_rx = kc_rx; aot_man.kc_bx = kc_bx; aot_man.kc_ro = kc_ro; aot_man.kc_rs = kc_rs;
            aot_man.sptm_ro = sptm_ro; aot_man.sptm_rx = sptm_rx; aot_man.sptm_rw = sptm_rw; aot_man.sptm_le = sptm_le;
            aot_man.txm_rw = txm_rw; aot_man.txm_le = txm_le; aot_man.kc_rw = kc_rw; aot_man.kc_le = kc_le;
            aot_man.vctx = *vctx;
            aot_man.s3_desc_cnt = vphone_hv_g_s3_desc_cnt;
            memcpy(aot_man.s3_descs, vphone_hv_g_s3_descs, sizeof(aot_man.s3_descs));
            const struct { uint64_t gpa; uint64_t len; } muts[VPHONE_AOT_MUT_COUNT] = {
                { txm_bx,  tm.bx_sz }, { kc_bx,   km.bx_sz }, { kc_rs,   km.rs_sz },
                { sptm_rw, sm.rw_sz }, { sptm_le, sm.le_sz }, { txm_rw,  tm.rw_sz },
                { txm_le,  tm.le_sz }, { kc_rw,   km.rw_sz }, { kc_le,   km.le_sz },
            };
            for (uint32_t i = 0; i < VPHONE_AOT_MUT_COUNT; i++) {
                aot_man.mut[i].gpa = muts[i].gpa;
                aot_man.mut[i].len = muts[i].len;
            }
            aot_save(cache_dfd, aot_key, &aot_man);
        }
        if (cache_dfd >= 0) close(cache_dfd);
        __asm__ volatile("dsb ish" ::: "memory");
        atomic_store_explicit(&vphone_hv_g_sptm_rewritten, 1, memory_order_release);
    }

    vphone_dt_node_t *root = vphone_dt_parse(dt_raw, dt_sz);
    free(dt_raw); dt_raw = NULL;
    if (!root) {
        malloc_zone_pressure_relief(NULL, 0);
        vphone_hv_set_err(err_buf, err_cap, "DeviceTree parse failed");
        return false;
    }
    vphone_dt_sanitize_templates(root); vphone_dt_trim_cpus(root, vphone_hv_g_smp_cpus); vphone_dt_remove_child(root, "vram");
    vphone_dt_node_t *chosen = vphone_dt_find(root, "chosen"), *mmap_n = vphone_dt_find(chosen, "memory-map"), *defs = vphone_dt_find(root, "defaults"), *mem_n = vphone_dt_find(root, "memory");
    uint64_t ecid = vphone_hv_g_ecid; uint32_t z32 = 0, dscl = vphone_hv_g_scale, cid = 0xfe01U, bid = 0x90U, sflag = atomic_load(&vphone_hv_g_use_sep) ? 1U : 0U;
    uint8_t rseed[256], cl4[192];
    arc4random_buf(rseed, sizeof(rseed));
    arc4random_buf(cl4, sizeof(cl4));
    uint32_t rseed_len = vphone_dt_prop_len(chosen, "random-seed");
    if (rseed_len < 64 || rseed_len > 256) rseed_len = 256;
    uint32_t cl4_len = vphone_dt_prop_len(chosen, "cl4-entropy");
    if (cl4_len < 64 || cl4_len > 192) cl4_len = 192;
    const struct { const char *k; const void *v; uint32_t s; } cp[] = {
        {"dram-base",&db,8},{"dram-size",&vphone_hv_g_dram_size,8},{"display-scale",&dscl,4},{"boot-manifest-hash",vphone_hv_g_bmh,48},{"kernel-ctrr-to-be-enabled",&z32,4},
        {"chip-id",&cid,4},{"board-id",&bid,4},{"unique-chip-id",&ecid,8},{"sepfw-load-at-boot",&sflag,4},{"protected-data-access",&sflag,4},{"random-seed",rseed,rseed_len},{"cl4-entropy",cl4,cl4_len}};
    for (size_t i = 0; i < sizeof(cp)/sizeof(cp[0]); i++) vphone_dt_set_prop(chosen, cp[i].k, cp[i].v, cp[i].s);
    (void)memset_s(rseed, sizeof(rseed), 0, sizeof(rseed));
    (void)memset_s(cl4, sizeof(cl4), 0, sizeof(cl4));
    if (mem_n) vphone_dt_set_range(mem_n, "reg", db, vphone_hv_g_dram_size);
    vphone_dt_populate_nvram(chosen);
    forward_system_volume_root_hash(chosen);
    static const struct __attribute__((packed)) { uint64_t a, l; uint32_t w, s; } io[] = {
        {0x10000000ULL,0x10000000ULL,0x20000002U,0},{0x20000000ULL,0x10000000ULL,0x20000002U,0},{0x30000000ULL,0x10000000ULL,0x20000002U,0},{0x40000000ULL,0x40000000ULL,0xa0000002U,0}};
    if (defs) vphone_dt_set_prop(defs, "pmap-io-ranges", io, sizeof(io));
    const struct { const char *n; uint64_t a, b; } mr[] = {
        {"TXM-ro",txm_ro,tm.ro_sz},{"TXM-rx",txm_rx,tm.rx_sz},{"TXM-bx",txm_bx,tm.bx_sz},{"TrustCache",tc_pa,tc_sz},{"BootKC-rx",kc_rx,km.rx_sz},{"BootKC-bx",kc_bx,km.bx_sz},
        {"BootKC-ro",kc_ro,km.ro_sz},{"DeviceTree",dt_pa,dt_slot},{"SPTM-ro",sptm_ro,sm.ro_sz},{"SPTM-rx",sptm_rx,sm.rx_sz},{"SPTM-rw",sptm_rw,sm.rw_sz},{"SPTM-le",sptm_le,sm.le_sz},
        {"TXM-rw",txm_rw,tm.rw_sz},{"TXM-le",txm_le,tm.le_sz},{"BootKC-rw",kc_rw,km.rw_sz},{"BootKC-le",kc_le,km.le_sz},{"BootArgs",ba_pa,0x4000ULL},{"SEPFW",sep_stage,0x400000ULL},
        {"TXM-entry",tm.entry_va,0},{"TXM-virt",tm.virt_base,0},{"BootKC-entry",km.entry_va,0},{"BootKC-virt",km.virt_base,0},{"slide",0,0},
        {"CL4-rx",~0ULL,0},{"CL4-ro",~0ULL,0},{"CL4-rw",~0ULL,0},{"CL4-le",~0ULL,0},{"CL4-dummypage",~0ULL,0},{"CL4-entry",~0ULL,0},{"CL4-virt",~0ULL,0},
        {"AuxKC-ro",~0ULL,0},{"AuxKC-rx",~0ULL,0},{"AuxKC-rw",~0ULL,0},{"AuxKC-le",~0ULL,0}};
    for (size_t i = 0; i < sizeof(mr)/sizeof(mr[0]); i++) vphone_dt_set_range(mmap_n, mr[i].n, mr[i].a, mr[i].b);
    if (km.rs_sz) vphone_dt_set_range(mmap_n, "BootKC-rs", kc_rs, km.rs_sz);
    if (!vphone_hv_g_boot_disk) vphone_dt_set_range(mmap_n, "RAMDisk", rd_pa, rd_sz_raw); else vphone_dt_remove_prop(mmap_n, "RAMDisk");
    size_t dt_need = vphone_dt_serialize(root, NULL);
    if (dt_need > dt_slot || !vphone_hv_valid_dram(dt_pa, dt_need)) {
        vphone_dt_free(root);
        malloc_zone_pressure_relief(NULL, 0);
        vphone_hv_set_err(err_buf, err_cap, "DeviceTree serialized size exceeds reserved slot");
        return false;
    }
    size_t dt_out_len = vphone_dt_serialize(root, vphone_hv_g_ram + (dt_pa - db));
    vphone_dt_free(root);

    uint8_t *ba = vphone_hv_g_ram + (ba_pa - db);
    struct __attribute__((packed)) { uint64_t ver, va, pa, sz, tok; } bah = {0x00020002ULL, 0xfffffe0000000000ULL, db, vphone_hv_g_dram_size, top_of_k};
    uint64_t dt_va = bah.va + (dt_pa - db); uint32_t dt_l32 = (uint32_t)dt_out_len;
    memcpy(ba, &bah, sizeof(bah)); memcpy(ba + 0x060, &dt_va, 8); memcpy(ba + 0x068, &dt_l32, 4);
    memcpy(ba + 0x478, &vphone_hv_g_dram_size, 8); memcpy(ba + 0x480, &elog_pa, 8);
    strncpy((char *)(ba + 0x06c), vphone_hv_g_cmdline ? vphone_hv_g_cmdline : (vphone_hv_g_boot_disk ? "rd=disk0s1 serial=3 debug=0x14e -v keepsyms=1" : "rd=md0 serial=3 debug=0x14e -v keepsyms=1"), 0x3ff);
    ((char *)(ba + 0x06c))[0x3ff] = '\0';

    malloc_zone_pressure_relief(NULL, 0);

    *out_entry_pa = sptm_ro + (sm.entry_va - sm.virt_base);
    *out_ba_pa = ba_pa;
    *out_sep_stage = sep_stage;
    return true;
}
