/* Test the private scheduling path with a synthetic in-memory worker. No guest
 * image, firmware, application or data files required. */
#include "../vphone_hv_sep_vcpu.c"
#include <assert.h>
#include <signal.h>
#include <sys/wait.h>

#define HV_OK(call) assert((call) == HV_SUCCESS)

typedef enum { POKE, PAUSE, STOP } action_t;
typedef struct { sep_child_t *c; action_t action; } request_t;

static void *interrupt_waiter(void *arg) {
    request_t *req = arg;
    sep_child_t *c = req->c;
    pthread_mutex_lock(&c->wake_lock);
    /* Started under wake_lock. Its first release must be the parked wait. */
    assert(c->parked && !c->vcpu_ok);
    if (req->action == STOP) {
        atomic_store(&c->shm->stop, 1);
    } else if (req->action == PAUSE) {
        c->paused = true;
        atomic_store(&c->shm->paused_req, 1);
        atomic_fetch_add(&c->kick_gen, 1);
        pthread_cond_broadcast(&c->rx_sep_cv);
        pthread_mutex_unlock(&c->wake_lock);
        /* Verify pause ACK is served while still parked (zero HVF slot needed). */
        for (int tries = 0; tries < 200 && !atomic_load(&c->shm->paused_ack); tries++) usleep(1000);
        assert(atomic_load(&c->shm->paused_ack) == 1);
        pthread_mutex_lock(&c->wake_lock);
        assert(c->parked && !c->vcpu_ok);
        /* Trigger snapshot save ('D') while parked if a snap_dir is configured. */
        if (c->shm->snap_dir[0]) {
            atomic_store(&c->shm->snap_done, 0);
            atomic_store(&c->shm->snap_rc, -1);
            atomic_store(&c->shm->snap_save_req, 1);
            pthread_cond_broadcast(&c->rx_sep_cv);
            pthread_mutex_unlock(&c->wake_lock);
            for (int tries = 0; tries < 500 && !atomic_load(&c->shm->snap_done); tries++) usleep(1000);
            assert(atomic_load(&c->shm->snap_done) == 1);
            assert(atomic_load(&c->shm->snap_rc) == 0);
            pthread_mutex_lock(&c->wake_lock);
            assert(c->parked && !c->vcpu_ok);
        }
        /* Resume ('R') so sep_try_park re-acquires the HVF domain and returns. */
        c->paused = false;
        atomic_store(&c->shm->paused_req, 0);
        pthread_cond_broadcast(&c->rx_sep_cv);
        pthread_mutex_unlock(&c->wake_lock);
        return NULL;
    } else {
        vphone_sep_int_shm_mbox_push(c->shm, 1, 17, 8);
        child_sync_spi(c);
    }
    atomic_fetch_add(&c->kick_gen, 1);
    pthread_cond_broadcast(&c->rx_sep_cv);
    pthread_mutex_unlock(&c->wake_lock);
    return NULL;
}

static void *ram(size_t n) {
    void *p = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    assert(p != MAP_FAILED);
    return p;
}

static unsigned attempts;
static hv_return_t transient(hv_vm_config_t cfg) {
    assert(cfg == NULL);
    return ++attempts < 3 ? HV_NO_RESOURCES : HV_SUCCESS;
}
static hv_return_t rejected(hv_vm_config_t cfg) {
    assert(cfg == NULL);
    ++attempts;
    return HV_DENIED;
}
static hv_return_t busy(hv_vm_config_t cfg) {
    assert(cfg == NULL);
    ++attempts;
    return HV_NO_RESOURCES;
}

static void check_startup(void) {
    assert(vphone_hv_create_initial_vm(transient, false) == HV_NO_RESOURCES);
    assert(attempts == 1);
    attempts = 0;
    HV_OK(vphone_hv_create_initial_vm(transient, true));
    assert(attempts == 3);
    attempts = 0;
    assert(vphone_hv_create_initial_vm(rejected, true) == HV_DENIED);
    assert(attempts == 1);
    attempts = 0;
    assert(vphone_hv_create_initial_vm(busy, true) == HV_NO_RESOURCES);
    assert(attempts > 1);

    sep_shm_t shm = {0};
    sep_child_t child = {.shm = &shm, .snap_load_mode = true};
    sep_fail_start(&child, EAGAIN);
    assert(atomic_load(&shm.started) && atomic_load(&shm.start_rc) == EAGAIN);
    assert(atomic_load(&shm.snap_done) && atomic_load(&shm.snap_rc) == -1);
}

int main(int argc, char **argv) {
    bool stop = argc == 2 && !strcmp(argv[1], "--stop");
    alarm(30);
    if (argc == 1) check_startup();
    sep_child_t *c = calloc(1, sizeof(*c));
    assert(c);
    sep_shm_t shm = {0};
    atomic_flag_clear(&shm.lock);
    if (argc == 2 && !strcmp(argv[1], "--lost-parent")) {
        alarm(10);
        /* 1) Real MAP_SHARED shm_lock across fork(): parent holds shm->lock and is killed
         *    with SIGKILL while the child worker spins in shm_lock() and must exit 0. */
        sep_shm_t *shared = mmap(NULL, sizeof(*shared), PROT_READ | PROT_WRITE,
                                 MAP_ANON | MAP_SHARED, -1, 0);
        assert(shared != MAP_FAILED);
        atomic_flag_clear(&shared->lock);
        int p_ready[2], p_exit[2];
        assert(pipe(p_ready) == 0 && pipe(p_exit) == 0);
        pid_t mid = fork();
        assert(mid >= 0);
        if (mid == 0) {
            close(p_ready[0]);
            close(p_exit[0]);
            shm_lock(shared);
            pid_t worker = fork();
            assert(worker >= 0);
            if (worker == 0) {
                alarm(5);
                vphone_sep_int_parent_pid = getppid();
                assert(vphone_sep_int_parent_pid > 1);
                pid_t me = getpid();
                assert(write(p_ready[1], &me, sizeof(me)) == (ssize_t)sizeof(me));
                close(p_ready[1]);
                /* p_exit[1] stays open until _exit(0) inside shm_lock(). */
                shm_lock(shared);
                /* Unreachable: parent was SIGKILLed while holding shared->lock. */
                char bad = 'X';
                (void)write(p_exit[1], &bad, 1);
                _exit(1);
            }
            close(p_ready[1]);
            close(p_exit[1]);
            for (;;) pause();
        }
        close(p_ready[1]);
        close(p_exit[1]);
        pid_t worker_pid = 0;
        assert(read(p_ready[0], &worker_pid, sizeof(worker_pid)) == (ssize_t)sizeof(worker_pid));
        close(p_ready[0]);
        assert(worker_pid > 1);
        /* Give the worker a moment to enter shm_lock(), then SIGKILL its parent. */
        usleep(20000);
        assert(kill(mid, SIGKILL) == 0);
        int st = 0;
        assert(waitpid(mid, &st, 0) == mid && WIFSIGNALED(st) && WTERMSIG(st) == SIGKILL);
        /* Worker must exit well before its alarm(5) without writing 'X', closing p_exit[1] (EOF). */
        struct pollfd pfd = { .fd = p_exit[0], .events = POLLIN | POLLHUP };
        int prc = poll(&pfd, 1, 1500);
        if (prc != 1) (void)kill(worker_pid, SIGKILL);
        assert(prc == 1);
        char ch = 0;
        assert(read(p_exit[0], &ch, 1) == 0);
        close(p_exit[0]);
        munmap(shared, sizeof(*shared));

        /* 2) Reparented startup guard: pass valid CLI args + backed shm_fd so removing the
         *    getppid() <= 1 guard enters sep_child_main() and _exit(1)s before writing to p_rc. */
        char shm_tpl[] = "/tmp/vphone-sep-idle-shm-XXXXXX";
        int shm_fd = mkstemp(shm_tpl);
        assert(shm_fd >= 0);
        assert(unlink(shm_tpl) == 0);
        assert(ftruncate(shm_fd, (off_t)sizeof(sep_shm_t)) == 0);
        char shm_fd_str[16];
        snprintf(shm_fd_str, sizeof(shm_fd_str), "%d", shm_fd);
        int p_rc[2];
        assert(pipe(p_rc) == 0);
        pid_t mid2 = fork();
        assert(mid2 >= 0);
        if (mid2 == 0) {
            close(p_rc[0]);
            pid_t orphan = fork();
            assert(orphan >= 0);
            if (orphan == 0) {
                alarm(5);
                for (int tries = 0; tries < 500 && getppid() > 1; tries++) usleep(5000);
                char *fake_argv[] = {
                    "vphone-hv",
                    "--shm-fd", shm_fd_str,
                    "--cmd-fd", "0",
                    "--evt-fd", "0",
                    "--opensep", "/nonexistent-opensep-bin",
                    NULL
                };
                int rc = (getppid() <= 1) ? vphone_hv_sep_worker_main(9, fake_argv) : -1;
                assert(write(p_rc[1], &rc, sizeof(rc)) == (ssize_t)sizeof(rc));
                close(p_rc[1]);
                _exit(0);
            }
            close(p_rc[1]);
            _exit(0);
        }
        close(p_rc[1]);
        close(shm_fd);
        assert(waitpid(mid2, &st, 0) == mid2);
        int orphan_rc = -1;
        assert(read(p_rc[0], &orphan_rc, sizeof(orphan_rc)) == (ssize_t)sizeof(orphan_rc));
        close(p_rc[0]);
        assert(orphan_rc == 1);
        puts("SEP lost-parent SIGKILL and reparented-startup tests passed");
        return 0;
    }
    atomic_store(&shm.in_tz0, 1);
    int active = sep_idle_poll_ms(c, 0, 0);
    assert(active == 1);
    const int expected_backoff[] = {1, 1, 4, 1, 16, 1, 64, 1, 160, 1, 160, 1};
    c->idle_probes = 0;
    for (uint32_t k = 0; k < sizeof(expected_backoff) / sizeof(expected_backoff[0]); k++) {
        assert(sep_idle_poll_ms(c, 0, 0) == expected_backoff[k]);
        sep_idle_note_probe(c);
    }
    assert(sep_idle_poll_ms(c, 'K', 0) == active);
    assert(sep_idle_poll_ms(c, 'R', 0) == active);
    c->idle_probes = 0;
    c->parked = true;
    c->park_timer_at = 5000000000ULL;
    assert(sep_idle_poll_ms(c, 0, 0) > active);
    assert(sep_idle_poll_ms(c, 'K', 0) == active);
    assert(sep_idle_poll_ms(c, 'R', 0) == active);
    assert(sep_idle_poll_ms(c, 0, c->park_timer_at + 1) == active);
    assert(sep_idle_poll_ms(c, 0, c->park_timer_at - 5000000ULL) == active + 5);
    c->park_timer_at = 0;
    assert(sep_idle_poll_ms(c, 0, 1) <= 2 * active);
    c->paused = true;
    assert(sep_idle_poll_ms(c, 0, 1) > active);
    c->paused = false;
    c->parked = false;
    c->shm = &shm;
    pthread_mutex_init(&c->spi_lock, NULL);
    pthread_mutex_init(&c->wake_lock, NULL);
    pthread_cond_init(&c->rx_sep_cv, NULL);
    c->allow_park = true;
    c->rom = ram(SEP_ROM_SIZE);
    c->ram = ram(SEP_RAM_SIZE);
    c->tz0 = ram(SEP_TZ0_SIZE);
    c->ap_size = 0x4000;
    c->ap_base = VPHONE_DRAM_BASE;
    c->ap_ram = ram(c->ap_size);
    assert(sep_create_domain(c, false));
    hv_vcpu_t v;
    hv_vcpu_exit_t *ex = NULL;
    HV_OK(hv_vcpu_create(&v, &ex, NULL));
    c->vcpu = v;
    c->vcpu_ok = true;
    uint64_t offset = mach_absolute_time() - 789;
    HV_OK(hv_vcpu_set_vtimer_offset(v, offset));
    HV_OK(hv_vcpu_set_sys_reg(v, HV_SYS_REG_SCTLR_EL1, 0));
    HV_OK(hv_vcpu_set_sys_reg(v, HV_SYS_REG_CNTV_CTL_EL0, 0));
    HV_OK(hv_vcpu_set_sys_reg(v, HV_SYS_REG_CNTP_CTL_EL0, 0));
    uint64_t pc = SEP_ROM_IPA + 4;
    HV_OK(hv_vcpu_set_reg(v, HV_REG_PC, pc));
    HV_OK(hv_vcpu_set_reg(v, HV_REG_CPSR, 0x3c5));
    assert(!sep_after_wfi(c, v, pc));
    uint32_t wfi = 0xd503207fU;
    memcpy(c->rom, &wfi, 4);
    assert(sep_after_wfi(c, v, pc));
    assert(!sep_after_wfi(c, v, 0));
    assert(!sep_after_wfi(c, v, pc + 1));
    assert(!sep_after_wfi(c, v, SEP_RAM_IPA + SEP_RAM_SIZE + 4));

    pthread_mutex_lock(&c->wake_lock);
    assert(sep_can_wait(c, 0));
    shm_lock(&shm);
    assert(!sep_can_wait(c, 0));
    assert(!shm_try_lock(&shm)); /* the owner still holds it */
    shm_unlock(&shm);
    assert(sep_can_wait(c, 0));
    assert(!sep_can_wait(c, 1));
    atomic_store(&shm.paused_req, 1);
    assert(!sep_can_wait(c, 0));
    atomic_store(&shm.paused_req, 0);
    vphone_sep_int_shm_mbox_push(&shm, 1, 10, 11);
    assert(!sep_can_wait(c, 0));
    uint64_t lo, hi;
    assert(vphone_sep_int_shm_mbox_pop(&shm, 1, &lo, &hi));
    assert(lo == 10 && hi == 11);

    char snap_dir[] = "/tmp/vphone-sep-idle-snap-XXXXXX";
    /* The stop worker exits in sep_try_park without a snapshot or teardown. */
    if (!stop) assert(mkdtemp(snap_dir) != NULL);
    for (unsigned i = 0; i < 32; i++) {
        HV_OK(hv_vcpu_set_reg(v, HV_REG_X5, 0x100 + i));
        c->ap_ram[i] = (uint8_t)i;
        c->ram[i] = (uint8_t)(31 - i);
        c->tz0[i] = (uint8_t)(99 - i);
        /* Exercise parked snapshot save on the first PAUSE iteration. */
        if (!stop && i == 1) snprintf(shm.snap_dir, sizeof(shm.snap_dir), "%s", snap_dir);
        else shm.snap_dir[0] = '\0';
        request_t req = {c, stop ? STOP : i % 2 ? PAUSE : POKE};
        pthread_t t;
        assert(pthread_create(&t, NULL, interrupt_waiter, &req) == 0);
        sep_try_park(c, &v, &ex, offset, i, pc);
        assert(!stop);
        assert(c->vcpu_ok && c->vcpu == v && !c->parked && ex);
        pthread_mutex_unlock(&c->wake_lock);
        assert(pthread_join(t, NULL) == 0);
        pthread_mutex_lock(&c->wake_lock);
        assert(atomic_load(&c->kick_gen) == i + 1);
        if (req.action == PAUSE) {
            assert(atomic_load(&shm.paused_ack) == 0);
            if (i == 1) {
                char sep_path[512];
                snprintf(sep_path, sizeof(sep_path), "%s/sep.bin", snap_dir);
                assert(vphone_sep_validate_snapshot_file(sep_path) == 0);
                assert(unlink(sep_path) == 0);
            }
        } else {
            assert(!sep_can_wait(c, i + 1));
            assert(vphone_sep_int_shm_mbox_pop(&shm, 1, &lo, &hi));
            assert(lo == 17 && hi == 8);
        }
        assert(sep_can_wait(c, i + 1));
        uint64_t value;
        HV_OK(hv_vcpu_get_reg(v, HV_REG_X5, &value));
        assert(value == 0x100 + i);
        HV_OK(hv_vcpu_get_reg(v, HV_REG_PC, &value));
        assert(value == pc);
        HV_OK(hv_vcpu_get_vtimer_offset(v, &value));
        assert(value == offset);
        assert(c->ap_ram[i] == i && c->ram[i] == 31 - i && c->tz0[i] == 99 - i);
    }
    /* A quiet guest must wake for its own timer without a host message. */
    mach_timebase_info_data_t tb;
    assert(mach_timebase_info(&tb) == KERN_SUCCESS);
    uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t cval = mach_absolute_time() - offset + 350000000ULL * tb.denom / tb.numer;
    HV_OK(hv_vcpu_set_sys_reg(v, HV_SYS_REG_CNTV_CVAL_EL0, cval));
    HV_OK(hv_vcpu_set_sys_reg(v, HV_SYS_REG_CNTV_CTL_EL0, 1));
    sep_try_park(c, &v, &ex, offset, 32, pc);
    assert(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start >= 200000000ULL);
    uint64_t actual;
    HV_OK(hv_vcpu_get_sys_reg(v, HV_SYS_REG_CNTV_CVAL_EL0, &actual));
    assert(actual == cval && !c->parked && c->vcpu_ok);

    /* An imminent guest timer must prevent parking. */
    HV_OK(hv_vcpu_set_sys_reg(v, HV_SYS_REG_CNTV_CVAL_EL0, 1));
    HV_OK(hv_vcpu_set_sys_reg(v, HV_SYS_REG_CNTV_CTL_EL0, 1));
    assert(sep_compute_wfi_ns(v, offset, 0, 1000000000ULL) == 0);
    sep_try_park(c, &v, &ex, offset, 32, pc);
    assert(!c->parked && c->vcpu_ok);
    pthread_mutex_unlock(&c->wake_lock);
    HV_OK(hv_vcpu_destroy(v));
    HV_OK(hv_vm_destroy());
    pthread_cond_destroy(&c->rx_sep_cv);
    pthread_mutex_destroy(&c->wake_lock);
    pthread_mutex_destroy(&c->spi_lock);
    munmap(c->rom, SEP_ROM_SIZE);
    munmap(c->ram, SEP_RAM_SIZE);
    munmap(c->tz0, SEP_TZ0_SIZE);
    munmap(c->ap_ram, c->ap_size);
    assert(rmdir(snap_dir) == 0);
    free(c);
    puts("SEP idle wake, pause, parked-snapshot, register and mailbox tests passed");
    return 0;
}
