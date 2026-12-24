#define _DARWIN_C_SOURCE
#include "vphone_hv_main_internal.h"
#include "vphone_hv_sep_internal.h"
#include "vphone_hv_snap.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <bsm/libbsm.h>
#include <mach/mach_vm.h>
#include <mach/mach_time.h>
#include <mach-o/dyld.h>
#include <malloc/malloc.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

uint8_t *vphone_sep_int_read_bin(const char *path, size_t *out_len) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    if (sz <= 0) { fclose(f); return NULL; }
    fseek(f, 0, SEEK_SET);
    uint8_t *buf = malloc((size_t)sz);
    if (!buf || fread(buf, 1, (size_t)sz, f) != (size_t)sz) { free(buf); fclose(f); return NULL; }
    fclose(f);
    *out_len = (size_t)sz;
    return buf;
}

static bool der_peek(const uint8_t *b, size_t n, size_t off, uint8_t *tag, size_t *vo, size_t *vl) {
    if (off + 2 > n) return false;
    *tag = b[off];
    uint8_t l0 = b[off + 1];
    size_t hdr = 2, vlen = l0;
    if (l0 & 0x80u) {
        size_t nb = l0 & 0x7fu;
        if (!nb || nb > 4 || off + 2 + nb > n) return false;
        vlen = 0;
        for (size_t i = 0; i < nb; i++) vlen = (vlen << 8) | b[off + 2 + i];
        hdr = 2 + nb;
    }
    if (off + hdr + vlen > n) return false;
    *vo = off + hdr; *vl = vlen;
    return true;
}

/* Wrap a DER IM4P in a manifestless DER IMG4 SEQUENCE { IA5String "IMG4", IM4P }. */
uint8_t *vphone_sep_int_wrap_im4p_as_img4(const char *path, size_t *out_len) {
    size_t n = 0;
    uint8_t *raw = vphone_sep_int_read_bin(path, &n);
    if (!raw) return NULL;
    uint8_t tag = 0, t0 = 0;
    size_t vo = 0, vl = 0, t0o = 0, t0l = 0;
    if (!der_peek(raw, n, 0, &tag, &vo, &vl) || tag != 0x30 ||
        !der_peek(raw, n, vo, &t0, &t0o, &t0l) || t0 != 0x16 || t0l != 4) {
        free(raw);
        malloc_zone_pressure_relief(NULL, 0);
        return NULL;
    }
    if (memcmp(raw + t0o, "IMG4", 4) == 0) { *out_len = n; return raw; }
    if (memcmp(raw + t0o, "IM4P", 4) != 0) {
        free(raw);
        malloc_zone_pressure_relief(NULL, 0);
        return NULL;
    }

    static const uint8_t magic[6] = { 0x16, 0x04, 'I', 'M', 'G', '4' };
    size_t clen = sizeof(magic) + n, tmp = clen, nb = 0;
    uint8_t hdr[8] = { 0x30 };
    size_t hlen = 2;
    if (clen < 0x80u) {
        hdr[1] = (uint8_t)clen;
    } else {
        while (tmp) { nb++; tmp >>= 8; }
        hdr[1] = (uint8_t)(0x80u | nb);
        for (size_t i = 0; i < nb; i++) hdr[2 + i] = (uint8_t)((clen >> ((nb - 1 - i) * 8)) & 0xffu);
        hlen = 2 + nb;
    }
    uint8_t *out = malloc(hlen + clen);
    if (!out) {
        free(raw);
        malloc_zone_pressure_relief(NULL, 0);
        return NULL;
    }
    memcpy(out, hdr, hlen);
    memcpy(out + hlen, magic, sizeof(magic));
    memcpy(out + hlen + sizeof(magic), raw, n);
    free(raw);
    malloc_zone_pressure_relief(NULL, 0);
    *out_len = hlen + clen;
    return out;
}

bool vphone_sep_preload_firmware(vphone_dt_node_t *root, const char *path, uint8_t *stage, uint64_t stage_pa,
                                 size_t stage_len) {
    vphone_dt_node_t *map = vphone_dt_find(vphone_dt_find(root, "chosen"), "memory-map");
    vphone_dt_node_t *sep = vphone_dt_find(vphone_dt_find(root, "arm-io"), "sep");
    size_t n = 0, vo = 0, vl = 0, t0o = 0, t0l = 0;
    uint8_t tag = 0, t0 = 0;
    uint8_t *img = vphone_sep_int_read_bin(path, &n);
    const char *why = NULL;
    if (!img) why = "it cannot be read";
    else if (!der_peek(img, n, 0, &tag, &vo, &vl) || tag != 0x30 || !der_peek(img, n, vo, &t0, &t0o, &t0l) ||
             t0 != 0x16 || t0l != 4 || memcmp(img + t0o, "IMG4", 4) != 0) why = "it is not an IMG4";
    else if (VPHONE_ALIGN16K(n) > stage_len) why = "it is larger than the memory reserved for it";
    else if (!map || !sep) why = "the device tree has no place for it";
    if (why) {
        fprintf(stderr, "[SEP] firmware not preloaded: %s\n", why);
        free(img);
        return false;
    }
    /* The kernel frees whole pages of the range when the SEP is up, so the range ends on one. */
    size_t len = (size_t)VPHONE_ALIGN16K(n);
    const uint32_t loaded = 1U;
    memcpy(stage, img, n);
    memset(stage + n, 0, len - n);
    free(img);
    vphone_dt_set_range(map, "SEPFW", stage_pa, len);
    vphone_dt_set_prop(sep, "sepfw-loaded", &loaded, sizeof(loaded));
    fprintf(stderr, "[SEP] firmware preloaded: %zu bytes at 0x%llx\n", n, (unsigned long long)stage_pa);
    return true;
}

struct vphone_sep {
    sep_shm_t *shm;
    uint8_t *ap_ram;
    uint64_t ap_base, ap_size;
    char *sepfw_path;
    vphone_spi_fn spi_cb;
    void *spi_ctx;
    pthread_mutex_t spi_lock;
    bool spi52, spi53, evt_on;
    pid_t child_pid;
    int cmd_wr, evt_rd;
    pthread_t evt_th;
};

static void ap_sync_spi(vphone_sep_t *s) {
    if (!s || !s->spi_cb) return;
    shm_lock(s->shm);
    bool v52 = ((s->shm->mbox[0].irq_en & (1u << 4)) != 0) && (s->shm->mbox[0].count > 0);
    bool v53 = ((s->shm->mbox[0].irq_en & (1u << 5)) != 0) && (s->shm->mbox[1].count == 0);
    shm_unlock(s->shm);
    pthread_mutex_lock(&s->spi_lock);
    if (v52 != s->spi52) { s->spi52 = v52; s->spi_cb(VPHONE_SPI_SEP_RX, v52, s->spi_ctx); }
    if (v53 != s->spi53) { s->spi53 = v53; s->spi_cb(VPHONE_SPI_SEP_TX, v53, s->spi_ctx); }
    pthread_mutex_unlock(&s->spi_lock);
}

void vphone_sep_int_shm_mbox_push(sep_shm_t *shm, int dst, uint64_t lo, uint64_t hi) {
    shm_lock(shm);
    mbox_side_t *d = &shm->mbox[dst];
    if (d->count < MBOX_Q_CAP) {
        d->q[d->tail][0] = lo; d->q[d->tail][1] = hi;
        d->tail = (d->tail + 1) % MBOX_Q_CAP;
        d->count++;
        d->raw_status |= (1u << 4);
    }
    shm_unlock(shm);
    atomic_fetch_add(&shm->msgs, 1);
}

bool vphone_sep_int_shm_mbox_pop(sep_shm_t *shm, int side, uint64_t *lo, uint64_t *hi) {
    bool ok = false;
    shm_lock(shm);
    mbox_side_t *m = &shm->mbox[side];
    if (m->count > 0) {
        *lo = m->q[m->head][0]; *hi = m->q[m->head][1];
        m->head = (m->head + 1) % MBOX_Q_CAP;
        if (--m->count == 0) m->raw_status &= ~(1u << 4);
        ok = true;
    } else { *lo = 0; *hi = 0; }
    shm_unlock(shm);
    return ok;
}

uint64_t vphone_sep_int_shm_slot_r(sep_shm_t *shm, int side, uint64_t off, uint32_t sz, bool *popped) {
    uint64_t lo = 0, hi = 0, v = 0;
    *popped = false;
    if (sz == 4) {
        if (off == 0x100) {
            shm_lock(shm);
            mbox_side_t *m = &shm->mbox[side];
            if (m->count > 0) { lo = m->q[m->head][0]; hi = m->q[m->head][1]; }
            m->rx_lo = lo; m->rx_hi = hi;
            shm_unlock(shm);
            return (uint32_t)lo;
        }
        shm_lock(shm);
        mbox_side_t *m = &shm->mbox[side];
        if (off == 0x104) v = (uint32_t)(m->rx_lo >> 32);
        else if (off == 0x108) v = (uint32_t)m->rx_hi;
        else if (off == 0x10c) v = (uint32_t)(m->rx_hi >> 32);
        shm_unlock(shm);
        if (off == 0x10c) { vphone_sep_int_shm_mbox_pop(shm, side, &lo, &hi); *popped = true; }
        return v;
    }
    if (off == 0x100) {
        vphone_sep_int_shm_mbox_pop(shm, side, &lo, &hi); *popped = true;
        shm_lock(shm); shm->mbox[side].rx_lo = lo; shm->mbox[side].rx_hi = hi; shm_unlock(shm);
        return lo;
    }
    if (off == 0x108) { shm_lock(shm); v = shm->mbox[side].rx_hi; shm_unlock(shm); }
    return v;
}

bool vphone_sep_int_shm_slot_w(sep_shm_t *shm, int side, uint64_t off, uint32_t sz, uint64_t val, uint64_t *out_lo, uint64_t *out_hi) {
    bool push = false;
    shm_lock(shm);
    mbox_side_t *m = &shm->mbox[side];
    if (sz == 4) {
        if (off == 0x200) m->tx_lo = (m->tx_lo & ~0xffffffffULL) | (uint32_t)val;
        else if (off == 0x204) m->tx_lo = (m->tx_lo & 0xffffffffULL) | ((uint64_t)(uint32_t)val << 32);
        else if (off == 0x208) m->tx_hi = (m->tx_hi & ~0xffffffffULL) | (uint32_t)val;
        else if (off == 0x20c) { m->tx_hi = (m->tx_hi & 0xffffffffULL) | ((uint64_t)(uint32_t)val << 32); *out_lo = m->tx_lo; *out_hi = m->tx_hi; push = true; }
    } else {
        if (off == 0x200) { m->tx_lo = val; m->tx_hi = 0; }
        else if (off == 0x208) { m->tx_hi = val; *out_lo = m->tx_lo; *out_hi = val; push = true; }
    }
    shm_unlock(shm);
    return push;
}

uint32_t vphone_sep_int_shm_reg_r(sep_shm_t *shm, int side, uint64_t off) {
    shm_lock(shm);
    mbox_side_t *m = &shm->mbox[side], *p = &shm->mbox[side ^ 1];
    uint32_t v = 0;
    if (off == 0x10) v = m->ctrl;
    else if (off == 0x14) v = (m->raw_status & ~(3u << 4)) |
                              ((m->count > 0) ? (1u << 4) : 0u) |
                              ((p->count == 0) ? (1u << 5) : 0u);
    else if (off == 0x18) v = m->irq_en;
    else if (off == 0x1c) v = (m->count == 0) ? (1u << 17) : ((uint32_t)(m->count < 15 ? m->count : 15) << 20);
    else if (off == 0x20) v = (p->count >= MBOX_Q_CAP) ? ((1u << 16) | (15u << 20)) : (1u << 17);
    shm_unlock(shm);
    return v;
}

void vphone_sep_int_shm_reg_w(sep_shm_t *shm, int side, uint64_t off, uint32_t val) {
    shm_lock(shm);
    mbox_side_t *m = &shm->mbox[side];
    if (off == 0x10) { m->ctrl = val; if (val & 1u) m->raw_status |= (1u << 31); }
    else if (off == 0x14) {
        if (val & (1u << 31)) m->raw_status |= (1u << 31);
        if ((val & (1u << 4)) && m->count == 0) m->raw_status &= ~(1u << 4);
        if (val & (1u << 5)) m->raw_status &= ~(1u << 5);
    } else if (off == 0x18) {
        m->irq_en = val;
    }
    shm_unlock(shm);
}

bool vphone_sep_int_decode_isv0(uint32_t w, isv0_t *o) {
    memset(o, 0, sizeof(*o));
    if ((w & 0x7e000000u) == 0x28000000u) {
        uint32_t opc = (w >> 30) & 3u, mode = (w >> 23) & 3u;
        if (opc != 0 && opc != 2) return false;
        o->pair = true; o->load = ((w >> 22) & 1u) != 0; o->sz = (opc == 2) ? 8u : 4u;
        o->rt1 = (int)(w & 31u); o->rt2 = (int)((w >> 10) & 31u); o->rn = (int)((w >> 5) & 31u);
        if (mode == 1 || mode == 3) o->wb = (int64_t)((int32_t)(w << 10) >> 25) * (int64_t)o->sz;
        return true;
    }
    if ((w & 0x3b200000u) == 0x38000000u) {
        o->load = (((w >> 22) & 3u) != 0); o->sz = 1u << ((w >> 30) & 3u);
        o->rt1 = (int)(w & 31u); o->rn = (int)((w >> 5) & 31u);
        if (!((w >> 24) & 1u) && (((w >> 10) & 3u) == 1 || ((w >> 10) & 3u) == 3))
            o->wb = (int64_t)((int32_t)(w << 11) >> 23);
        return true;
    }
    if ((w & 0x3f000000u) == 0x08000000u && ((w >> 23) & 1u)) {
        o->load = ((w >> 22) & 1u) != 0; o->sz = 1u << ((w >> 30) & 3u);
        o->rt1 = (int)(w & 31u); o->rn = (int)((w >> 5) & 31u);
        return true;
    }
    return false;
}

static void *ap_evt_thread(void *arg) {
    vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_AUX_EFFICIENCY);
    vphone_sep_t *s = (vphone_sep_t *)arg;
    char ch = 0;
    while (read(s->evt_rd, &ch, 1) == 1) {
        if (atomic_load(&s->shm->stop)) break;
        ap_sync_spi(s);
    }
    return NULL;
}

static void ap_ensure_evt_thread(vphone_sep_t *s) {
    if (s->evt_on) return;
    s->evt_on = true;
    pthread_create(&s->evt_th, NULL, ap_evt_thread, s);
}

static int sep_create_shm(sep_shm_t **out_shm) {
    static atomic_uint g_shm_seq = 0;
    for (int attempt = 0; attempt < 16; attempt++) {
        char name[32];
        unsigned seq = atomic_fetch_add_explicit(&g_shm_seq, 1U, memory_order_relaxed);
        snprintf(name, sizeof(name), "/vps_%u_%u_%u", (unsigned)getpid() & 0xffffU, seq & 0xffU, arc4random() & 0xfffU);
        int fd = shm_open(name, O_CREAT | O_EXCL | O_RDWR, 0600);
        if (fd < 0) {
            if (errno == EEXIST) continue;
            return -1;
        }
        (void)shm_unlink(name);
        (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
        if (ftruncate(fd, (off_t)sizeof(sep_shm_t)) != 0) {
            close(fd);
            return -1;
        }
        sep_shm_t *shm = mmap(NULL, sizeof(sep_shm_t), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        if (shm == MAP_FAILED) {
            close(fd);
            return -1;
        }
        memset(shm, 0, sizeof(*shm));
        atomic_flag_clear(&shm->lock);
        *out_shm = shm;
        return fd;
    }
    return -1;
}

/* A memory entry is a port, and posix_spawn gives a child no port of this task's. The child is told
 * a bootstrap name instead, asks the port behind it for the entry, and maps what the answer holds. */
#define SEP_RAM_PORT_ASK   0x56504801
#define SEP_RAM_PORT_GIVE  0x56504802
/* A loaded Mac can take minutes to start the child, so the limit is generous. The time counts only
 * while the Mac is awake. */
uint32_t vphone_sep_int_ask_limit_ms = 300000U;
#define SEP_RAM_PORT_LOG_MS 10000U
typedef struct { mach_msg_header_t h; mach_msg_body_t body; mach_msg_port_descriptor_t port; } sep_ram_port_give_t;

int vphone_sep_int_spawn_with_port(pid_t *pid, const char *path, const posix_spawn_file_actions_t *fa,
                                   posix_spawnattr_t *attr, char *const argv[], mach_port_t port, name_t name) {
    mach_port_t rx = MACH_PORT_NULL;
    snprintf(name, sizeof(name_t), "com.vphone.hv.ram.%d.%08x%08x", getpid(), arc4random(), arc4random());
    if (bootstrap_check_in(bootstrap_port, name, &rx) != KERN_SUCCESS) {
        fprintf(stderr, "[SEP] cannot register %s to pass guest DRAM\n", name);
        return EAGAIN;
    }
    int rc = posix_spawn(pid, path, fa, attr, argv, environ);
    bool given = false;
    const uint64_t start_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t log_ms = SEP_RAM_PORT_LOG_MS;
    while (rc == 0 && !given) {
        const uint64_t waited_ms = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start_ns) / 1000000ULL;
        if (waited_ms >= vphone_sep_int_ask_limit_ms) {
            fprintf(stderr, "[SEP] worker %d did not ask for guest DRAM within %llu s\n", *pid, waited_ms / 1000ULL);
            kill(*pid, SIGKILL); waitpid(*pid, NULL, 0); *pid = 0; rc = ETIMEDOUT;
            break;
        }
        if (waited_ms >= log_ms) {
            fprintf(stderr, "[SEP] worker %d has not asked for guest DRAM after %llu s, waiting up to %u s\n",
                    *pid, waited_ms / 1000ULL, vphone_sep_int_ask_limit_ms / 1000U);
            log_ms *= 2U;
        }
        struct { mach_msg_header_t h; mach_msg_audit_trailer_t t; } ask = {0};
        kern_return_t kr = mach_msg(&ask.h, MACH_RCV_MSG | MACH_RCV_TIMEOUT | MACH_RCV_TRAILER_TYPE(MACH_MSG_TRAILER_FORMAT_0) |
                                    MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT), 0, sizeof(ask), rx, 100, MACH_PORT_NULL);
        if (kr == MACH_RCV_TIMED_OUT) {
            /* The child's exit ends the wait. With SIGCHLD ignored there is no status left to collect. */
            pid_t w = waitpid(*pid, NULL, WNOHANG);
            if (w == *pid || (w < 0 && errno == ECHILD)) { *pid = 0; rc = ECHILD; }
            continue;
        }
        if (kr == MACH_RCV_TOO_LARGE) continue; /* not the request, and already destroyed */
        if (kr != KERN_SUCCESS) { kill(*pid, SIGKILL); waitpid(*pid, NULL, 0); *pid = 0; rc = EIO; continue; }
        /* Any process of this user can look the name up; only the child just spawned gets the entry. */
        if (ask.h.msgh_id != SEP_RAM_PORT_ASK || audit_token_to_pid(ask.t.msgh_audit) != *pid ||
            MACH_MSGH_BITS_REMOTE(ask.h.msgh_bits) != MACH_MSG_TYPE_MOVE_SEND_ONCE) {
            mach_msg_destroy(&ask.h);
            continue;
        }
        sep_ram_port_give_t give = {
            .h = {MACH_MSGH_BITS_COMPLEX | MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND_ONCE, 0), sizeof(give), ask.h.msgh_remote_port,
                  MACH_PORT_NULL, 0, SEP_RAM_PORT_GIVE},
            .body = {1},
            .port = {port, 0, 0, MACH_MSG_TYPE_COPY_SEND, MACH_MSG_PORT_DESCRIPTOR},
        };
        if (mach_msg(&give.h, MACH_SEND_MSG, sizeof(give), 0, MACH_PORT_NULL, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL) != KERN_SUCCESS) {
            mach_msg_destroy(&give.h);
            kill(*pid, SIGKILL); waitpid(*pid, NULL, 0); *pid = 0; rc = EIO;
        }
        given = true;
    }
    /* With the receive right gone the name is, and a request still queued gets a dead reply port. */
    (void)mach_port_mod_refs(mach_task_self(), rx, MACH_PORT_RIGHT_RECEIVE, -1);
    return rc;
}

uint8_t *vphone_sep_int_map_port(const char *name, uint64_t size) {
    mach_port_t srv = MACH_PORT_NULL, reply = MACH_PORT_NULL;
    mach_vm_address_t a = 0;
    bool ok = false;
    if (bootstrap_look_up(bootstrap_port, name, &srv) != KERN_SUCCESS || !MACH_PORT_VALID(srv)) return NULL;
    if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &reply) == KERN_SUCCESS) {
        mach_msg_header_t ask = {MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE), sizeof(ask), srv, reply, 0,
                                 SEP_RAM_PORT_ASK};
        struct { sep_ram_port_give_t g; mach_msg_trailer_t t; } in = {0};
        /* The wait ends without the entry too: a parent that refuses or is gone destroys the reply right. */
        if (mach_msg(&ask, MACH_SEND_MSG, sizeof(ask), 0, MACH_PORT_NULL, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL) == KERN_SUCCESS &&
            mach_msg(&in.g.h, MACH_RCV_MSG, 0, sizeof(in), reply, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL) == KERN_SUCCESS) {
            if ((in.g.h.msgh_bits & MACH_MSGH_BITS_COMPLEX) && in.g.h.msgh_id == SEP_RAM_PORT_GIVE && in.g.body.msgh_descriptor_count == 1 &&
                in.g.port.type == MACH_MSG_PORT_DESCRIPTOR && MACH_PORT_VALID(in.g.port.name)) {
                ok = mach_vm_map(mach_task_self(), &a, size, 0, VM_FLAGS_ANYWHERE, in.g.port.name, 0, FALSE, VM_PROT_READ | VM_PROT_WRITE,
                                 VM_PROT_READ | VM_PROT_WRITE, VM_INHERIT_NONE) == KERN_SUCCESS;
            }
            /* The mapping holds the memory; the port goes, so nothing this process starts can get it. */
            mach_msg_destroy(&in.g.h);
        }
        (void)mach_port_mod_refs(mach_task_self(), reply, MACH_PORT_RIGHT_RECEIVE, -1);
    }
    (void)mach_port_deallocate(mach_task_self(), srv);
    return ok ? (uint8_t *)(uintptr_t)a : NULL;
}

vphone_sep_t *vphone_sep_create(uint8_t *ap_ram, uint64_t dram_base, uint64_t dram_size,
                                const char *opensep_path, const char *sepfw_im4p_path,
                                const char *storage_path, vphone_spi_fn spi_cb, void *spi_ctx) {
    if (!opensep_path || access(opensep_path, R_OK) != 0) return NULL;
    sep_shm_t *shm = NULL;
    int shm_fd = sep_create_shm(&shm);
    if (shm_fd < 0 || !shm) return NULL;
    shm->boot_cntvct = vphone_hv_g_boot_cntvct ? vphone_hv_g_boot_cntvct : mach_absolute_time();

    int cp[2] = {-1, -1}, ep[2] = {-1, -1};
    if (pipe(cp) != 0) { close(shm_fd); munmap(shm, sizeof(*shm)); return NULL; }
    if (pipe(ep) != 0) { close(cp[0]); close(cp[1]); close(shm_fd); munmap(shm, sizeof(*shm)); return NULL; }
    (void)fcntl(cp[0], F_SETFD, FD_CLOEXEC); (void)fcntl(cp[1], F_SETFD, FD_CLOEXEC);
    (void)fcntl(ep[0], F_SETFD, FD_CLOEXEC); (void)fcntl(ep[1], F_SETFD, FD_CLOEXEC);

    char raw_exe[PATH_MAX], real_exe[PATH_MAX];
    uint32_t exe_sz = (uint32_t)sizeof(raw_exe);
    if (_NSGetExecutablePath(raw_exe, &exe_sz) != 0) {
        close(cp[0]); close(cp[1]); close(ep[0]); close(ep[1]); close(shm_fd); munmap(shm, sizeof(*shm));
        return NULL;
    }
    const char *exe_path = realpath(raw_exe, real_exe) ? real_exe : raw_exe;

    /* Move source FDs >= 20 so adddup2 targets (3, 5, 6) never collide. */
    int t_shm = fcntl(shm_fd, F_DUPFD_CLOEXEC, 20);
    int t_cmd = fcntl(cp[0], F_DUPFD_CLOEXEC, 20);
    int t_evt = fcntl(ep[1], F_DUPFD_CLOEXEC, 20);
    if (t_shm < 0 || t_cmd < 0 || t_evt < 0) {
        if (t_shm >= 0) close(t_shm);
        if (t_cmd >= 0) close(t_cmd);
        if (t_evt >= 0) close(t_evt);
        close(cp[0]); close(cp[1]); close(ep[0]); close(ep[1]); close(shm_fd); munmap(shm, sizeof(*shm));
        return NULL;
    }

    posix_spawn_file_actions_t fa;
    posix_spawnattr_t attr;
    posix_spawn_file_actions_init(&fa);
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);
    posix_spawn_file_actions_addinherit_np(&fa, STDIN_FILENO);
    posix_spawn_file_actions_addinherit_np(&fa, STDOUT_FILENO);
    posix_spawn_file_actions_addinherit_np(&fa, STDERR_FILENO);
    posix_spawn_file_actions_adddup2(&fa, t_shm, 3);
    posix_spawn_file_actions_adddup2(&fa, t_cmd, 5);
    posix_spawn_file_actions_adddup2(&fa, t_evt, 6);

    mach_port_t ram_entry = vphone_hv_g_ram_entry;
    char base_s[32], size_s[32];
    name_t ram_name = "";
    snprintf(base_s, sizeof(base_s), "0x%llx", (unsigned long long)dram_base);
    snprintf(size_s, sizeof(size_s), "0x%llx", (unsigned long long)dram_size);

    char *cargv[24];
    int narg = 0;
    cargv[narg++] = (char *)(uintptr_t)exe_path;
    cargv[narg++] = "--sep-worker";
    cargv[narg++] = "--shm-fd";    cargv[narg++] = "3";
    if (ram_entry != MACH_PORT_NULL) { cargv[narg++] = "--ram-port"; cargv[narg++] = ram_name; }
    cargv[narg++] = "--dram-base"; cargv[narg++] = base_s;
    cargv[narg++] = "--dram-size"; cargv[narg++] = size_s;
    cargv[narg++] = "--cmd-fd";    cargv[narg++] = "5";
    cargv[narg++] = "--evt-fd";    cargv[narg++] = "6";
    cargv[narg++] = "--opensep";   cargv[narg++] = (char *)(uintptr_t)opensep_path;
    if (sepfw_im4p_path && sepfw_im4p_path[0]) {
        cargv[narg++] = "--sepfw"; cargv[narg++] = (char *)(uintptr_t)sepfw_im4p_path;
    }
    if (storage_path && storage_path[0]) {
        cargv[narg++] = "--storage"; cargv[narg++] = (char *)(uintptr_t)storage_path;
    }
    cargv[narg] = NULL;

    pid_t pid = 0;
    int sprc = ram_entry != MACH_PORT_NULL
        ? vphone_sep_int_spawn_with_port(&pid, exe_path, &fa, &attr, cargv, ram_entry, ram_name)
        : posix_spawn(&pid, exe_path, &fa, &attr, cargv, environ);
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&attr);

    close(t_shm);
    close(t_cmd);
    close(t_evt);
    close(shm_fd);
    close(cp[0]);
    close(ep[1]);

    if (sprc != 0 || pid <= 0) {
        fprintf(stderr, "[SEP] starting the worker %s failed: %s\n", exe_path, strerror(sprc));
        close(cp[1]); close(ep[0]); munmap(shm, sizeof(*shm));
        return NULL;
    }

    vphone_sep_t *s = calloc(1, sizeof(*s));
    if (!s) { close(cp[1]); close(ep[0]); kill(pid, SIGKILL); waitpid(pid, NULL, 0); munmap(shm, sizeof(*shm)); return NULL; }
    s->shm = shm; s->ap_ram = ap_ram; s->ap_base = dram_base; s->ap_size = dram_size;
    s->spi_cb = spi_cb; s->spi_ctx = spi_ctx;
    s->child_pid = pid; s->cmd_wr = cp[1]; s->evt_rd = ep[0];
    pthread_mutex_init(&s->spi_lock, NULL);
    if (sepfw_im4p_path && sepfw_im4p_path[0]) s->sepfw_path = strdup(sepfw_im4p_path);
    return s;
}

static uint64_t sep_monotonic_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

int vphone_sep_pause(vphone_sep_t *s) {
    if (!s || !s->shm) return -1;
    atomic_store_explicit(&s->shm->paused_req, 1, memory_order_release);
    poke_fd(s->cmd_wr, 'H');
    if (!atomic_load_explicit(&s->shm->started, memory_order_acquire)) return 0;
    const uint64_t deadline_ns = sep_monotonic_ns() + 500000000ULL;
    while (!atomic_load_explicit(&s->shm->paused_ack, memory_order_acquire) &&
           !atomic_load_explicit(&s->shm->stop, memory_order_acquire)) {
        if (sep_monotonic_ns() >= deadline_ns) return -1;
        usleep(100);
    }
    ap_sync_spi(s);
    return 0;
}

int vphone_sep_resume(vphone_sep_t *s) {
    if (!s || !s->shm) return -1;
    ap_sync_spi(s);
    atomic_store_explicit(&s->shm->paused_req, 0, memory_order_release);
    poke_fd(s->cmd_wr, 'R');
    return 0;
}

int vphone_sep_start(vphone_sep_t *s) {
    if (!s) return -1;
    ap_ensure_evt_thread(s);
    atomic_store(&s->shm->preboot_done, 0);
    poke_fd(s->cmd_wr, 'S');
    for (int i = 0; i < 400 && !atomic_load(&s->shm->preboot_done) && !atomic_load(&s->shm->stop); i++) usleep(5000);
    return atomic_load(&s->shm->preboot_rc);
}

int vphone_sep_bootstrap_sepos(vphone_sep_t *s, uint64_t staging_pa) {
    if (!s) return -1;
    ap_ensure_evt_thread(s);
    s->shm->preboot_stage_pa = staging_pa;
    atomic_store(&s->shm->preboot_done, 0);
    poke_fd(s->cmd_wr, 'P');
    for (int i = 0; i < 1000 && !atomic_load(&s->shm->preboot_done) && !atomic_load(&s->shm->stop); i++) usleep(5000);
    return atomic_load(&s->shm->preboot_rc);
}

void vphone_sep_stop(vphone_sep_t *s) {
    if (!s) return;
    atomic_store(&s->shm->stop, 1);
    if (s->cmd_wr >= 0) { poke_fd(s->cmd_wr, 'Q'); close(s->cmd_wr); s->cmd_wr = -1; }
    if (s->child_pid > 0) {
        for (int i = 0; i < 40; i++) {
            if (waitpid(s->child_pid, NULL, WNOHANG) == s->child_pid) { s->child_pid = 0; break; }
            usleep(25000);
        }
        if (s->child_pid > 0) { kill(s->child_pid, SIGKILL); waitpid(s->child_pid, NULL, 0); s->child_pid = 0; }
    }
    if (s->evt_rd >= 0) { close(s->evt_rd); s->evt_rd = -1; }
    if (s->evt_on) { pthread_join(s->evt_th, NULL); s->evt_on = false; }
}

void vphone_sep_set_ecid(vphone_sep_t *sep, uint64_t ecid) {
    if (sep && sep->shm && ecid) sep->shm->ecid = ecid;
}

void vphone_sep_destroy(vphone_sep_t *s) {
    if (!s) return;
    vphone_sep_stop(s);
    free(s->sepfw_path);
    pthread_mutex_destroy(&s->spi_lock);
    munmap(s->shm, sizeof(sep_shm_t));
    free(s);
    malloc_zone_pressure_relief(NULL, 0);
}

static void ap_push_to_sep(vphone_sep_t *s, uint64_t lo, uint64_t hi) {
    if ((lo & 0xffu) == 0xffu && ((lo >> 16) & 0xffu) == 0x06u && s->sepfw_path && s->ap_ram) {
        uint64_t ipa = (uint64_t)(lo >> 32) << 12;
        if (ipa >= s->ap_base && (ipa - s->ap_base) < s->ap_size) {
            uint8_t *p = s->ap_ram + (ipa - s->ap_base);
            size_t avail = (size_t)(s->ap_size - (ipa - s->ap_base));
            bool has_img4 = (avail >= 12 && p[0] == 0x30 &&
                             (memcmp(p + 6, "IMG4", 4) == 0 ||
                              memcmp(p + 7, "IMG4", 4) == 0 ||
                              memcmp(p + 8, "IMG4", 4) == 0));
            if (!has_img4) {
                size_t img4_len = 0;
                uint8_t *img4 = vphone_sep_int_wrap_im4p_as_img4(s->sepfw_path, &img4_len);
                if (img4) {
                    if (img4_len <= avail && memcmp(p, img4, img4_len) != 0) {
                        memcpy(p, img4, img4_len);
                        atomic_thread_fence(memory_order_seq_cst);
                    }
                    free(img4);
                    malloc_zone_pressure_relief(NULL, 0);
                }
            }
        }
    }
    vphone_sep_int_shm_mbox_push(s->shm, 1, lo, hi);
    ap_sync_spi(s);
    poke_fd(s->cmd_wr, 'K');
}

uint64_t vphone_sep_mmio_read(vphone_sep_t *s, uint64_t ipa, uint32_t sz) {
    if (!s || ipa < VPHONE_SEP_MBOX_BASE || ipa >= VPHONE_SEP_MBOX_BASE + SEP_MBOX_SIZE) return 0;
    atomic_fetch_add(&s->shm->r_cnt, 1);
    uint64_t off = ipa - VPHONE_SEP_MBOX_BASE;
    if (off >= 0x100 && off <= 0x10c) {
        bool pop = false;
        uint64_t v = vphone_sep_int_shm_slot_r(s->shm, 0, off, sz ? sz : 8u, &pop);
        if (pop) { ap_sync_spi(s); poke_fd(s->cmd_wr, 'K'); }
        return v;
    }
    return vphone_sep_int_shm_reg_r(s->shm, 0, off);
}

void vphone_sep_mmio_write(vphone_sep_t *s, uint64_t ipa, uint32_t sz, uint64_t val) {
    if (!s || ipa < VPHONE_SEP_MBOX_BASE || ipa >= VPHONE_SEP_MBOX_BASE + SEP_MBOX_SIZE) return;
    atomic_fetch_add(&s->shm->w_cnt, 1);
    uint64_t off = ipa - VPHONE_SEP_MBOX_BASE;
    if (off >= 0x200 && off <= 0x20c) {
        uint64_t lo = 0, hi = 0;
        if (vphone_sep_int_shm_slot_w(s->shm, 0, off, sz ? sz : 8u, val, &lo, &hi)) ap_push_to_sep(s, lo, hi);
    } else {
        vphone_sep_int_shm_reg_w(s->shm, 0, off, (uint32_t)val);
        ap_sync_spi(s);
    }
}

bool vphone_sep_handle_isv0(vphone_sep_t *s, hv_vcpu_t ap, uint64_t ipa, uint32_t insn) {
    if (!s || ipa < VPHONE_SEP_MBOX_BASE || ipa >= VPHONE_SEP_MBOX_BASE + SEP_MBOX_SIZE) return false;
    isv0_t op;
    if (!vphone_sep_int_decode_isv0(insn, &op)) return false;
    atomic_fetch_add(&s->shm->isv0_cnt, 1);
    uint64_t off = ipa - VPHONE_SEP_MBOX_BASE;
    uint64_t rn_base = (op.wb && op.rn < 31) ? get_g(ap, op.rn) : 0ULL;
    if (op.pair && op.sz == 8 && op.load && off == 0x100) {
        uint64_t lo = 0, hi = 0; vphone_sep_int_shm_mbox_pop(s->shm, 0, &lo, &hi);
        set_g(ap, op.rt1, lo); set_g(ap, op.rt2, hi);
        ap_sync_spi(s); poke_fd(s->cmd_wr, 'K');
    } else if (op.pair && op.sz == 8 && !op.load && off == 0x200) {
        ap_push_to_sep(s, get_g(ap, op.rt1), get_g(ap, op.rt2));
    } else if (!op.pair) {
        if (op.load) set_g(ap, op.rt1, vphone_sep_mmio_read(s, ipa, op.sz));
        else vphone_sep_mmio_write(s, ipa, op.sz, get_g(ap, op.rt1));
    } else {
        return false;
    }
    if (op.wb && op.rn < 31) set_g(ap, op.rn, (uint64_t)((int64_t)rn_base + op.wb));
    return true;
}

void vphone_sep_repulse_irq(vphone_sep_t *s) {
    if (!s || !s->spi_cb) return;
    shm_lock(s->shm);
    bool pending = (s->shm->mbox[0].count > 0) && ((s->shm->mbox[0].irq_en & (1u << 4)) != 0);
    shm_unlock(s->shm);
    if (pending) {
        pthread_mutex_lock(&s->spi_lock);
        s->spi_cb(VPHONE_SPI_SEP_RX, false, s->spi_ctx);
        s->spi_cb(VPHONE_SPI_SEP_RX, true, s->spi_ctx);
        s->spi52 = true;
        pthread_mutex_unlock(&s->spi_lock);
    }
}

void vphone_sep_get_stats(const vphone_sep_t *s, uint64_t *r_cnt, uint64_t *w_cnt,
                          uint64_t *isv0_cnt, uint64_t *msgs, bool *in_tz0, uint64_t *last_pc) {
    if (!s) return;
    if (r_cnt) *r_cnt = atomic_load(&s->shm->r_cnt);
    if (w_cnt) *w_cnt = atomic_load(&s->shm->w_cnt);
    if (isv0_cnt) *isv0_cnt = atomic_load(&s->shm->isv0_cnt);
    if (msgs) *msgs = atomic_load(&s->shm->msgs);
    if (in_tz0) *in_tz0 = (atomic_load(&s->shm->in_tz0) != 0);
    if (last_pc) *last_pc = atomic_load(&s->shm->last_pc);
}

int vphone_sep_save_snapshot(vphone_sep_t *s, const char *snap_dir) {
    if (!s || !s->shm || !snap_dir) return -1;
    snprintf(s->shm->snap_dir, sizeof(s->shm->snap_dir), "%s", snap_dir);
    atomic_store_explicit(&s->shm->snap_done, 0, memory_order_release);
    atomic_store_explicit(&s->shm->snap_rc, -1, memory_order_release);
    poke_fd(s->cmd_wr, 'D');
    for (int i = 0; i < 600 && !atomic_load_explicit(&s->shm->snap_done, memory_order_acquire); i++)
        usleep(5000);
    return atomic_load_explicit(&s->shm->snap_done, memory_order_acquire)
         ? atomic_load_explicit(&s->shm->snap_rc, memory_order_acquire) : -1;
}

int vphone_sep_load_snapshot(vphone_sep_t *s, const char *snap_dir) {
    if (!s || !s->shm || !snap_dir) return -1;
    ap_ensure_evt_thread(s);
    snprintf(s->shm->snap_dir, sizeof(s->shm->snap_dir), "%s", snap_dir);
    atomic_store_explicit(&s->shm->snap_done, 0, memory_order_release);
    atomic_store_explicit(&s->shm->snap_rc, -1, memory_order_release);
    poke_fd(s->cmd_wr, 'L');
    for (int i = 0; i < 600 && !atomic_load_explicit(&s->shm->snap_done, memory_order_acquire); i++)
        usleep(5000);
    return atomic_load_explicit(&s->shm->snap_done, memory_order_acquire)
         ? atomic_load_explicit(&s->shm->snap_rc, memory_order_acquire) : -1;
}
