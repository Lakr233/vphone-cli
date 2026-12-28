/* The way a TLB flush takes on hosts without hv_vcpu_invalidate_tlb: the vCPU is sent through a stub in the
 * guest's EL1 and comes back with HVC #0x5057. The registers and hv_vcpu_run are fakes, the rest is the real
 * code, so this needs neither a guest nor the hypervisor entitlement. */
#define _DARWIN_C_SOURCE
#include "../vphone_hv_main_internal.h"
#include "../vphone_hv_snap.h"

#include <assert.h>
#include <dispatch/dispatch.h>
#include <fcntl.h>
#include <pthread.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static const uint64_t k_dram_base = VPHONE_DRAM_BASE;
static const uint64_t k_dram_size = 4ULL * 1024ULL * 1024ULL;
static const uint64_t k_shadow_ipa = VPHONE_DRAM_BASE + 0x10000000ULL;
static const uint64_t k_stub_va = 0xfffffe0007004000ULL;
static const uint64_t k_stub_va_one_page = 20ULL, k_stub_all_is = 60ULL, k_stub_vaa_is = 80ULL;
static const uint64_t k_tt1 = VPHONE_DRAM_BASE + 0x8000ULL;
static const uint64_t k_app_x0 = 0x1122334455667788ULL;
static const uint64_t k_asid = 7ULL << 48;
static const uint64_t k_el0 = 0ULL, k_el1h = 4ULL, k_el1h_masked = 0x3c5ULL;

// MARK: - Fake vCPU

static uint64_t g_regs[64], g_sys_regs[65536];
static hv_vcpu_exit_t g_exit;
static void (*g_guest)(uint32_t run_no);
static uint32_t g_runs;
static dispatch_semaphore_t g_kicked;

hv_return_t hv_vcpu_get_reg(hv_vcpu_t vcpu, hv_reg_t reg, uint64_t *value) {
    (void)vcpu;
    assert((uint32_t)reg < 64U);
    *value = g_regs[reg];
    return HV_SUCCESS;
}

hv_return_t hv_vcpu_set_reg(hv_vcpu_t vcpu, hv_reg_t reg, uint64_t value) {
    (void)vcpu;
    assert((uint32_t)reg < 64U);
    g_regs[reg] = value;
    return HV_SUCCESS;
}

hv_return_t hv_vcpu_get_sys_reg(hv_vcpu_t vcpu, hv_sys_reg_t reg, uint64_t *value) {
    (void)vcpu;
    *value = g_sys_regs[(uint16_t)reg];
    return HV_SUCCESS;
}

hv_return_t hv_vcpu_set_sys_reg(hv_vcpu_t vcpu, hv_sys_reg_t reg, uint64_t value) {
    (void)vcpu;
    g_sys_regs[(uint16_t)reg] = value;
    return HV_SUCCESS;
}

hv_return_t hv_vcpu_run(hv_vcpu_t vcpu) {
    (void)vcpu;
    g_exit.reason = HV_EXIT_REASON_CANCELED;
    g_guest(++g_runs);
    return HV_SUCCESS;
}

static bool g_host_flush_works;

hv_return_t hv_vcpu_invalidate_tlb(hv_vcpu_t vcpu, hv_tlbi_op_t op, uint64_t value) {
    (void)vcpu;
    (void)op;
    (void)value;
    return g_host_flush_works ? HV_SUCCESS : HV_ERROR;
}

hv_return_t hv_vcpus_exit(hv_vcpu_t *vcpus, uint32_t count) {
    (void)vcpus;
    if (count > 0U && g_kicked) dispatch_semaphore_signal(g_kicked);
    return HV_SUCCESS;
}

/* A snapshot needs the state of an interrupt controller. */
hv_gic_state_t hv_gic_state_create(void) { return (hv_gic_state_t)dispatch_semaphore_create(0); }

hv_return_t hv_gic_state_get_size(hv_gic_state_t state, size_t *size) {
    (void)state;
    *size = 16U;
    return HV_SUCCESS;
}

hv_return_t hv_gic_state_get_data(hv_gic_state_t state, void *data) {
    (void)state;
    memset(data, 0, 16U);
    return HV_SUCCESS;
}

static uint64_t pc(void) { return g_regs[HV_REG_PC]; }
static uint64_t cpsr(void) { return g_regs[HV_REG_CPSR]; }
static uint64_t x0(void) { return g_regs[HV_REG_X0]; }

static void guest_is_at(uint64_t at_pc, uint64_t at_cpsr) {
    g_regs[HV_REG_PC] = at_pc;
    g_regs[HV_REG_CPSR] = at_cpsr;
    g_regs[HV_REG_X0] = k_app_x0;
}

static vphone_hv_vmm_ctx_t g_vctx;

static vphone_hv_ap_cpu_t *fresh_cpu(uint32_t id) {
    vphone_hv_ap_cpu_t *cpu = &vphone_hv_g_cpu_ctxs[id];
    memset(cpu, 0, sizeof(*cpu));
    cpu->cpu_id = id;
    cpu->vcpu = id + 1U;
    cpu->asid_tlb_epoch = 1U;
    cpu->gxf.guest_ttbr0_el1 = k_asid;
    cpu->tlbi_stub_tt1 = k_tt1; /* As if the stub's mapping had been checked. */
    return cpu;
}

/* Maps page 1 of the root and lets every CPU look at it anew. */
static uint64_t *map_page_1(uint8_t *ram, uint64_t l1) {
    uint64_t l2 = l1 + 0x4000ULL, l3 = l1 + 0x8000ULL, page = l1 + 0xc000ULL;
    ((uint64_t *)(void *)(ram + (l1 - k_dram_base)))[0] = l2 | 3ULL;
    ((uint64_t *)(void *)(ram + (l2 - k_dram_base)))[0] = l3 | 3ULL;
    uint64_t *leaf = (uint64_t *)(void *)(ram + (l3 - k_dram_base)) + 1;
    *leaf = page | 0x0060000000000f23ULL;
    vphone_shadow_bump_l3_dirty_gen();
    atomic_fetch_add(&vphone_hv_g_root_epoch[vphone_hv_epoch_idx(l1)], 1ULL);
    return leaf;
}

static void flush(uint8_t kind, uint64_t va) {
    vphone_hv_arm_tlbi_or_jump(&g_vctx, vphone_hv_t_cpu->vcpu, kind, va, pc());
}

static void stub_done(void) {
    assert(vphone_hv_handle_hvc(&g_vctx, vphone_hv_t_cpu->vcpu, 0x5057U, pc() + 8U));
}

// MARK: - Stub

/* A second flush while the stub runs has to wait: the return state of the first one must survive. */
static void check_two_flushes(uint64_t app_pc, uint64_t app_cpsr) {
    vphone_hv_ap_cpu_t *cpu = fresh_cpu(0U);
    vphone_hv_t_cpu = cpu;
    uint64_t in_stub = (app_cpsr & 0xfULL) ? (app_cpsr | 0xc0ULL) : k_el1h_masked;
    guest_is_at(app_pc, app_cpsr);

    flush(TLBI_ALL_IS, 0ULL);
    assert(cpu->gxf.pending_tlbi_stub);
    assert(pc() == k_stub_va + k_stub_all_is && cpsr() == in_stub);

    g_regs[HV_REG_PC] += 4U;
    flush(TLBI_VAA_IS, 0x4000ULL);
    assert(pc() == k_stub_va + k_stub_all_is + 4U && cpsr() == in_stub);
    assert(cpu->gxf.deferred_tlbi == TLBI_VAA_IS && cpu->gxf.deferred_tlbi_va == 0x4000ULL);

    /* The first flush is done. The second one follows before the guest goes on. */
    stub_done();
    assert(cpu->gxf.pending_tlbi_stub && cpu->gxf.deferred_tlbi == TLBI_NONE);
    assert(pc() == k_stub_va + k_stub_vaa_is && cpsr() == in_stub && x0() == 4ULL);

    stub_done();
    assert(!cpu->gxf.pending_tlbi_stub);
    assert(pc() == app_pc && cpsr() == app_cpsr && x0() == k_app_x0);
}

static void test_second_flush_waits_for_the_stub(void) {
    check_two_flushes(0x104c3a000ULL, k_el0);
    check_two_flushes(0xfffffe0008123450ULL, k_el1h);
    /* An app that called a NULL function pointer and has not taken the fault yet. */
    check_two_flushes(0ULL, k_el0);
}

/* CPU 0 takes page 1 out of the shadow and owes the flush. It is in an app and has not flushed yet. */
static void owe_page_1(uint8_t *ram, vphone_shadow_t *sh, uint64_t l1) {
    uint64_t *leaf = map_page_1(ram, l1);

    vphone_hv_ap_cpu_t *cpu = fresh_cpu(0U);
    vphone_hv_t_cpu = cpu;
    cpu->shadow = sh;
    cpu->asid_arena_gen = vphone_shadow_arena_gen(sh);
    cpu->gxf.normal_sprr_perm_el0 = 0x2010002030100000ULL;
    cpu->gxf.normal_sprr_perm_el1 = 0x2020a52a302abaf5ULL;
    cpu->gxf.guest_ttbr0_el1 = k_asid | l1;
    bool changed = false;
    assert(vphone_hv_sync_cpu_shadow_full(cpu, l1, &changed) != 0ULL);
    vphone_hv_tlbi_settle(0U);

    *leaf = 0ULL;
    uint64_t kick_l1 = 0ULL, va = 0ULL;
    bool kick_all = false;
    uint8_t kind = TLBI_NONE;
    vphone_hv_publish_user_range(l1, VPHONE_PAGE_SZ, 1U, l1, &kick_l1, &kick_all, &kind, &va);
    assert(kind == TLBI_VAA_IS && va == VPHONE_PAGE_SZ);
    guest_is_at(0x104c3a000ULL, k_el0);
}

static uint8_t owed_to_cpu_1(void) {
    uint8_t owed = TLBI_NONE;
    uint64_t va = 0ULL;
    vphone_hv_tlbi_merge_owed_by_peers(1U, &owed, &va);
    return owed;
}

/* A CPU stays in debt until the flush that was asked for during the stub is done as well. */
static void test_debt_lasts_until_the_second_flush(uint8_t *ram, vphone_shadow_t *sh) {
    owe_page_1(ram, sh, k_dram_base + 0x100000ULL);
    flush(TLBI_VAA_IS, VPHONE_PAGE_SZ);
    flush(TLBI_ALL_IS, 0ULL);
    stub_done();
    assert(owed_to_cpu_1() == TLBI_VAA_IS);
    stub_done();
    assert(owed_to_cpu_1() == TLBI_NONE);
}

/* The host refused a flush, so the stub runs it. Before the stub is done the host flushes another page: that
 * does not pay for the first one. */
static void test_host_flush_does_not_pay_for_the_stub(uint8_t *ram, vphone_shadow_t *sh) {
    if (__builtin_available(macOS 27.0, *)) {
        owe_page_1(ram, sh, k_dram_base + 0x140000ULL);
        vphone_hv_g_has_host_tlbi = true;
        g_host_flush_works = false;
        flush(TLBI_VAA_IS, VPHONE_PAGE_SZ);
        assert(vphone_hv_t_cpu->gxf.pending_tlbi_stub);
        g_host_flush_works = true;
        flush(TLBI_VAA_IS, 9ULL * VPHONE_PAGE_SZ);
        vphone_hv_g_has_host_tlbi = false;
        assert(vphone_hv_t_cpu->gxf.pending_tlbi_stub && pc() == k_stub_va + k_stub_vaa_is);
        assert(owed_to_cpu_1() == TLBI_VAA_IS);
        stub_done();
        assert(owed_to_cpu_1() == TLBI_NONE);
    }
}

// MARK: - Snapshot

static const uint64_t k_marker = 0x5a17c0de5a17c0deULL;
static uint64_t g_saved_pc;
static bool g_saved_in_stub;
static char g_snap_dir[64];
static pthread_t g_saver;

static void *save_and_stop(void *arg) {
    (void)arg;
    char err[256] = {0};
    if (vphone_hv_snapshot_save_impl(g_snap_dir, false, true, err, sizeof(err)) != 0) {
        fprintf(stderr, "snapshot save: %s\n", err);
        abort();
    }
    atomic_store(&vphone_hv_g_clean_exit, 1);
    vphone_hv_vcpu_clear_pause_and_wake();
    return NULL;
}

/* The guest is at g_saved_pc, or in the stub on its way back there, when the snapshot is saved. */
static void guest_is_saved(uint32_t run_no) {
    assert(run_no == 1U);
    vphone_hv_t_cpu->gxf.genter_ret_pc = k_marker;
    guest_is_at(g_saved_pc, k_el0);
    if (g_saved_in_stub) flush(TLBI_ALL_IS, 0ULL);
    assert(pthread_create(&g_saver, NULL, save_and_stop, NULL) == 0);
    dispatch_semaphore_wait(g_kicked, DISPATCH_TIME_FOREVER);
}

/* Puts a byte where the saved flag of CPU 0 is. */
static void damage_saved_flag(uint8_t value) {
    char path[128];
    snprintf(path, sizeof(path), "%s/ap.bin", g_snap_dir);
    int fd = open(path, O_RDWR);
    struct stat st;
    assert(fd >= 0 && fstat(fd, &st) == 0);
    uint8_t *file = malloc((size_t)st.st_size);
    assert(file != NULL && pread(fd, file, (size_t)st.st_size, 0) == (ssize_t)st.st_size);
    const uint8_t *hit = memmem(file, (size_t)st.st_size, &k_marker, sizeof(k_marker));
    assert(hit != NULL);
    off_t at = (off_t)(hit - file) - (off_t)offsetof(vphone_hv_gxf_state_t, genter_ret_pc) +
               (off_t)offsetof(vphone_hv_gxf_state_t, pending_tlbi_stub);
    assert(pwrite(fd, &value, 1U, at) == 1);
    free(file);
    close(fd);
}

/* Runs the guest until it has saved itself. `parent` is an empty folder. */
static void save_guest(const char *parent, void (*guest)(uint32_t run_no)) {
    snprintf(g_snap_dir, sizeof(g_snap_dir), "%s/snap", parent);
    fresh_cpu(0U);
    g_guest = guest;
    g_runs = 0U;
    g_kicked = dispatch_semaphore_create(0);
    atomic_store(&vphone_hv_g_clean_exit, 0);
    vphone_hv_g_active_vctx = &g_vctx;
    vphone_hv_ap_vcpu_run(0U, 1U, &g_exit, 0ULL, 0ULL, &g_vctx);
    assert(pthread_join(g_saver, NULL) == 0);
    atomic_store(&vphone_hv_g_clean_exit, 0);
}

/* Saves the guest, puts `flag` in the file and loads it. A flush then has to go through the stub, or wait for
 * the one that is running. Waiting for a stub that is not running would be for good. */
static void check_load(uint64_t app_pc, bool in_stub, uint8_t flag) {
    char parent[] = "/tmp/vphone-tlbi-stub-XXXXXX";
    assert(mkdtemp(parent) != NULL);
    g_saved_pc = app_pc;
    g_saved_in_stub = in_stub;
    save_guest(parent, guest_is_saved);
    damage_saved_flag(flag);

    vphone_hv_vmm_ctx_t vctx = {0};
    assert(vphone_hv_snapshot_load_ap_meta(g_snap_dir, &vctx) == 0);
    vphone_hv_ap_cpu_t *cpu = fresh_cpu(0U);
    vphone_hv_t_cpu = cpu;
    guest_is_at(0xdeadULL, k_el1h);
    assert(vphone_hv_snapshot_restore_vcpu(cpu, 0U) == 0);
    cpu->tlbi_stub_tt1 = k_tt1;
    assert(cpu->gxf.genter_ret_pc == k_marker);
    assert(pc() == (in_stub ? k_stub_va + k_stub_all_is : app_pc));

    flush(TLBI_VAA_IS, 0x4000ULL);
    if (in_stub) {
        assert(pc() == k_stub_va + k_stub_all_is && cpu->gxf.deferred_tlbi == TLBI_VAA_IS);
        stub_done();
    }
    assert(pc() == k_stub_va + k_stub_vaa_is && cpu->gxf.deferred_tlbi == TLBI_NONE);
    stub_done();
    assert(pc() == app_pc && cpsr() == k_el0 && x0() == k_app_x0);
    vphone_hv_g_active_vctx = NULL;
    assert(vphone_snap_remove_tree(parent) == 0);
}

static void set_saved_version(uint32_t version) {
    char path[128];
    snprintf(path, sizeof(path), "%s/ap.bin", g_snap_dir);
    int fd = open(path, O_RDWR);
    uint32_t was = 0U;
    assert(fd >= 0 && pread(fd, &was, sizeof(was), 8) == (ssize_t)sizeof(was) && was == VPHONE_SNAP_VERSION); /* after the magic */
    assert(pwrite(fd, &version, sizeof(version), 8) == (ssize_t)sizeof(version));
    close(fd);
}

static const hv_sys_reg_t k_kernel_regs[4] = {HV_SYS_REG_ELR_EL1, HV_SYS_REG_SPSR_EL1, HV_SYS_REG_ESR_EL1, HV_SYS_REG_FAR_EL1};

/* SPTM runs and has written the kernel's exception registers. Older builds kept that in el1_saved alone. */
static void guest_is_saved_in_gxf(uint32_t run_no) {
    assert(run_no == 1U);
    vphone_hv_t_cpu->gxf.guarded = 1;
    for (uint32_t i = 0; i < 4U; i++) {
        vphone_hv_t_cpu->gxf.el1_saved[2U + i] = 100U + i;
        g_sys_regs[(uint16_t)k_kernel_regs[i]] = 0ULL;
    }
    guest_is_at(0xfffffe0007002000ULL, k_el1h_masked);
    assert(pthread_create(&g_saver, NULL, save_and_stop, NULL) == 0);
    dispatch_semaphore_wait(g_kicked, DISPATCH_TIME_FOREVER);
}

static void test_loaded_snapshot_has_what_sptm_wrote(void) {
    char parent[] = "/tmp/vphone-tlbi-stub-XXXXXX";
    assert(mkdtemp(parent) != NULL);
    save_guest(parent, guest_is_saved_in_gxf);
    set_saved_version(11U);
    vphone_hv_vmm_ctx_t vctx = {0};
    assert(vphone_hv_snapshot_load_ap_meta(g_snap_dir, &vctx) == 0);
    vphone_hv_ap_cpu_t *cpu = fresh_cpu(0U);
    vphone_hv_t_cpu = cpu;
    assert(vphone_hv_snapshot_restore_vcpu(cpu, 0U) == 0);
    assert(cpu->gxf.guarded);
    for (uint32_t i = 0; i < 4U; i++) assert(g_sys_regs[(uint16_t)k_kernel_regs[i]] == 100U + i);
    vphone_hv_g_active_vctx = NULL;
    assert(vphone_snap_remove_tree(parent) == 0);
}

static void test_loaded_snapshot_knows_whether_the_stub_runs(void) {
    vphone_hv_gxf_state_t gxf = {0};
    vphone_hv_gxf_after_load(&gxf, &g_vctx, k_stub_va);
    assert(gxf.pending_tlbi_stub);
    vphone_hv_gxf_after_load(&gxf, &g_vctx, k_stub_va + VPHONE_TLBI_STUB_SZ - 4U);
    assert(gxf.pending_tlbi_stub);
    vphone_hv_gxf_after_load(&gxf, &g_vctx, k_stub_va + VPHONE_TLBI_STUB_SZ);
    assert(!gxf.pending_tlbi_stub);
    vphone_hv_gxf_after_load(&gxf, &g_vctx, k_stub_va - 4U);
    assert(!gxf.pending_tlbi_stub);
    /* A guest whose firmware has no room for the stub, and an app at a low address. */
    vphone_hv_gxf_after_load(&gxf, &(vphone_hv_vmm_ctx_t){0}, 0ULL);
    assert(!gxf.pending_tlbi_stub);

    static const uint64_t k_app_pcs[] = {0x104c3a000ULL, 0ULL};
    /* Snapshots saved before the flag was there have 0, also while the stub runs. 1 is damage where it does not
     * run, and any other byte is damage anyway. */
    static const uint8_t k_flags[] = {0U, 1U, 2U, 0xffU};
    for (size_t p = 0; p < 2U; p++) {
        for (size_t f = 0; f < sizeof(k_flags); f++) {
            check_load(k_app_pcs[p], false, k_flags[f]);
            check_load(k_app_pcs[p], true, k_flags[f]);
        }
    }
    /* The flag is in what was padding, so older snapshots load. */
    assert(offsetof(vphone_hv_gxf_state_t, pending_tlbi_stub) == 29U);
    assert(offsetof(vphone_hv_gxf_state_t, genter_ret_pc) == 32U);
}

// MARK: - Kick and Pause

static const uint64_t k_run_l1 = VPHONE_DRAM_BASE + 0x200000ULL;
static const uint64_t k_run_pc = 0x104c3a000ULL;
static bool g_with_step;
static void *(*g_interrupter)(void *); /* Asks for a pause while the kick is on its way. */
static vphone_shadow_t *g_shadow;
static uint64_t *g_leaf;
static pthread_t g_interrupter_thread;
static dispatch_semaphore_t g_stepped;
static uint64_t g_pc_in_step, g_pc_after_kick, g_x0_after_kick;

static void *pause_and_resume(void *arg) {
    (void)arg;
    vphone_hv_vcpu_pause_user(); /* Comes back once the vCPU is parked. */
    vphone_hv_vcpu_resume_user();
    return NULL;
}

/* The debugger halts the guest, steps one instruction and lets it go on. */
static void *halt_and_step(void *arg) {
    (void)arg;
    const vphone_gdb_ops_t *gdb = vphone_hv_vcpu_get_gdb_ops();
    gdb->halt(NULL);
    gdb->release(NULL, true, 0U);
    dispatch_semaphore_wait(g_stepped, DISPATCH_TIME_FOREVER);
    gdb->halt(NULL); /* Comes back once the step is done and the vCPU is parked again. */
    gdb->release(NULL, false, 0U);
    return NULL;
}

/* Run 1: a peer takes a page away and kicks this CPU, in some cases while a pause is asked for as well.
 * Last run: the guest goes on, and must not get there without the flush.
 * With the debugger there is a run between them, for the step. It belongs to the app, not to the stub. */
static void guest_loses_a_page(uint32_t run_no) {
    vphone_hv_ap_cpu_t *cpu = vphone_hv_t_cpu;
    if (g_with_step && run_no == 2U) {
        g_pc_in_step = pc();
        assert(cpu->stepping);
        g_regs[HV_REG_PC] += 4U;
        g_exit.reason = HV_EXIT_REASON_EXCEPTION;
        g_exit.exception.syndrome = 0x32ULL << 26;
        dispatch_semaphore_signal(g_stepped);
        return;
    }
    if (run_no == (g_with_step ? 3U : 2U)) {
        g_pc_after_kick = pc();
        g_x0_after_kick = x0();
        atomic_store(&vphone_hv_g_clean_exit, 1);
        return;
    }
    assert(run_no == 1U);
    bool changed = false;
    cpu->gxf.guest_ttbr0_el1 = k_asid | k_run_l1;
    assert(vphone_hv_sync_cpu_shadow_full(cpu, k_run_l1, &changed) != 0ULL);
    guest_is_at(k_run_pc, k_el0);

    vphone_hv_ap_cpu_t *peer = fresh_cpu(1U);
    peer->shadow = g_shadow;
    peer->gxf.normal_sprr_perm_el0 = cpu->gxf.normal_sprr_perm_el0;
    peer->gxf.normal_sprr_perm_el1 = cpu->gxf.normal_sprr_perm_el1;
    *g_leaf = 0ULL;
    uint64_t kick_l1 = 0ULL, va = 0ULL;
    bool kick_all = false;
    uint8_t kind = TLBI_NONE;
    vphone_hv_t_cpu = peer;
    vphone_hv_publish_user_range(k_run_l1, VPHONE_PAGE_SZ, 1U, k_run_l1, &kick_l1, &kick_all, &kind, &va);
    vphone_hv_t_cpu = cpu;
    assert(kick_l1 == k_run_l1);

    if (g_interrupter) {
        assert(pthread_create(&g_interrupter_thread, NULL, g_interrupter, NULL) == 0);
        dispatch_semaphore_wait(g_kicked, DISPATCH_TIME_FOREVER);
    }
}

static void test_kick_is_not_lost(uint8_t *ram, vphone_shadow_t *sh, void *(*interrupter)(void *)) {
    g_leaf = map_page_1(ram, k_run_l1);

    fresh_cpu(0U)->shadow = sh;
    g_shadow = sh;
    g_interrupter = interrupter;
    g_with_step = interrupter == halt_and_step;
    g_stepped = dispatch_semaphore_create(0);
    g_guest = guest_loses_a_page;
    g_runs = 0U;
    g_kicked = interrupter ? dispatch_semaphore_create(0) : NULL;
    atomic_store(&vphone_hv_g_clean_exit, 0);
    vphone_hv_ap_vcpu_run(0U, 1U, &g_exit, 0ULL, 0ULL, &g_vctx);
    if (interrupter) assert(pthread_join(g_interrupter_thread, NULL) == 0);
    atomic_store(&vphone_hv_g_clean_exit, 0);

    assert(g_runs == (g_with_step ? 3U : 2U));
    if (g_with_step) assert(g_pc_in_step == k_run_pc);
    assert(g_pc_after_kick == k_stub_va + k_stub_va_one_page);
    assert(g_x0_after_kick == (k_asid | (VPHONE_PAGE_SZ >> 12)));
    assert(vphone_hv_g_cpu_ctxs[0].gxf.pending_tlbi_ret_pc == (g_with_step ? k_run_pc + 4U : k_run_pc));
}

int main(void) {
    vphone_hv_reset_globals();
    uint8_t *ram = calloc(1U, (size_t)k_dram_size);
    assert(ram != NULL);
    vphone_hv_g_ram = ram;
    vphone_hv_g_dram_base = k_dram_base;
    vphone_hv_g_dram_size = k_dram_size;
    vphone_hv_g_smp_cpus = 2U;
    vphone_hv_g_has_host_tlbi = false;
    g_vctx.tlbi_stub_pa = k_dram_base + 0x4000ULL;
    g_vctx.tlbi_stub_va = k_stub_va;
    g_sys_regs[(uint16_t)HV_SYS_REG_SCTLR_EL1] = 1ULL;
    g_sys_regs[(uint16_t)HV_SYS_REG_TTBR1_EL1] = k_tt1;
    vphone_shadow_t *sh = vphone_shadow_create(ram, k_dram_base, k_dram_size, k_shadow_ipa);
    assert(sh != NULL);

    test_second_flush_waits_for_the_stub();
    test_debt_lasts_until_the_second_flush(ram, sh);
    test_host_flush_does_not_pay_for_the_stub(ram, sh);
    test_kick_is_not_lost(ram, sh, NULL);
    test_kick_is_not_lost(ram, sh, pause_and_resume);
    test_kick_is_not_lost(ram, sh, halt_and_step);
    test_loaded_snapshot_knows_whether_the_stub_runs();
    test_loaded_snapshot_has_what_sptm_wrote();

    vphone_hv_t_cpu = NULL;
    vphone_shadow_destroy(sh);
    free(ram);
    vphone_hv_g_ram = NULL;
    printf("TLBIStubTests: all tests passed\n");
    return 0;
}
