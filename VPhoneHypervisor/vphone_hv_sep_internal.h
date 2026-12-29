#pragma once

#include "vphone_hv.h"
#include "vphone_hv_qos.h"

#include <mach/mach.h>
#include <sched.h>
#include <servers/bootstrap.h>
#include <spawn.h>
#include <stdatomic.h>
#include <unistd.h>

#define SEP_MBOX_SIZE      0x00001000ULL
#define MBOX_Q_CAP         64

typedef struct {
    uint64_t q[MBOX_Q_CAP][2];
    int head, tail, count;
    uint32_t ctrl, raw_status, irq_en;
    uint64_t rx_lo, rx_hi, tx_lo, tx_hi;
} mbox_side_t;

typedef struct {
    atomic_flag lock;
    mbox_side_t mbox[2]; /* 0 = AP inbox (from SEP), 1 = SEP inbox (from AP) */
    atomic_int stop, in_tz0, started, start_rc, preboot_done, preboot_rc, paused_req, paused_ack;
    atomic_ullong r_cnt, w_cnt, isv0_cnt, msgs, last_pc;
    uint64_t preboot_stage_pa, ecid, boot_cntvct;
    atomic_int snap_save_req, snap_done, snap_rc;
    char snap_dir[1152];
} sep_shm_t;

typedef struct { bool pair, load; uint32_t sz; int rt1, rt2, rn; int64_t wb; } isv0_t;

/* Process-local, set only at worker entry, before starting any threads. */
extern pid_t vphone_sep_int_parent_pid;

static inline bool shm_try_lock(sep_shm_t *shm) {
    return !atomic_flag_test_and_set_explicit(&shm->lock, memory_order_acquire);
}

static inline void shm_lock(sep_shm_t *shm) {
    unsigned spins = 0;
    while (!shm_try_lock(shm)) {
        /* A force-stopped AP may have owned this flag. Its worker must not
         * spin forever or try to recover a partially updated mailbox. */
        if (++spins == 256) {
            if (vphone_sep_int_parent_pid > 0 && getppid() != vphone_sep_int_parent_pid) _exit(0);
            spins = 0;
        }
        sched_yield();
    }
}

static inline void shm_unlock(sep_shm_t *shm) {
    atomic_flag_clear_explicit(&shm->lock, memory_order_release);
}

static inline uint64_t get_g(hv_vcpu_t v, int r) {
    uint64_t x = 0; if ((unsigned)r < 31u) hv_vcpu_get_reg(v, (hv_reg_t)(HV_REG_X0 + r), &x); return x;
}

static inline void set_g(hv_vcpu_t v, int r, uint64_t x) {
    if ((unsigned)r < 31u) hv_vcpu_set_reg(v, (hv_reg_t)(HV_REG_X0 + r), x);
}

static inline void poke_fd(int fd, char c) {
    if (fd >= 0) { ssize_t r = write(fd, &c, 1); (void)r; }
}

uint8_t *vphone_sep_int_read_bin(const char *path, size_t *out_len);
uint8_t *vphone_sep_int_wrap_im4p_as_img4(const char *path, size_t *out_len);
void     vphone_sep_int_shm_mbox_push(sep_shm_t *shm, int dst, uint64_t lo, uint64_t hi);
/* posix_spawn that also gives the child `port`: it writes to `name` (which argv must point at) the
 * bootstrap name the child asks, and returns once the child has the port, is gone (ECHILD) or did not
 * ask within vphone_sep_int_ask_limit_ms (ETIMEDOUT, the child is ended). */
extern uint32_t vphone_sep_int_ask_limit_ms;
int      vphone_sep_int_spawn_with_port(pid_t *pid, const char *path, const posix_spawn_file_actions_t *fa,
                                        posix_spawnattr_t *attr, char *const argv[], mach_port_t port, name_t name);
/* In that child: asks `name` for the port and maps `size` bytes of it. NULL when it fails. */
uint8_t *vphone_sep_int_map_port(const char *name, uint64_t size);
bool     vphone_sep_int_shm_mbox_pop(sep_shm_t *shm, int side, uint64_t *lo, uint64_t *hi);
uint64_t vphone_sep_int_shm_slot_r(sep_shm_t *shm, int side, uint64_t off, uint32_t sz, bool *popped);
bool     vphone_sep_int_shm_slot_w(sep_shm_t *shm, int side, uint64_t off, uint32_t sz, uint64_t val, uint64_t *out_lo, uint64_t *out_hi);
uint32_t vphone_sep_int_shm_reg_r(sep_shm_t *shm, int side, uint64_t off);
void     vphone_sep_int_shm_reg_w(sep_shm_t *shm, int side, uint64_t off, uint32_t val);
bool     vphone_sep_int_decode_isv0(uint32_t w, isv0_t *o);
