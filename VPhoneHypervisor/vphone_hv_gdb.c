#define _DARWIN_C_SOURCE
#include "vphone_hv_gdb.h"
#include "vphone_hv.h"
#include "vphone_hv_qos.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

enum {
    GDB_REG_X0        = 0,
    GDB_REG_FP        = 29,
    GDB_REG_LR        = 30,
    GDB_REG_SP        = 31,
    GDB_REG_PC        = 32,
    GDB_REG_CPSR      = 33,
    GDB_REG_V0        = 34,
    GDB_REG_FPSR      = 66,
    GDB_REG_FPCR      = 67,
    GDB_REG_TTBR0_EL1 = 68,
    GDB_REG_TTBR1_EL1 = 69,
    GDB_REG_VBAR_EL1  = 70,
    GDB_REG_TPIDR_EL1 = 71,
    GDB_REG_SCTLR_EL1 = 72,
    GDB_REG_ELR_EL1   = 73,
    GDB_REG_ESR_EL1   = 74,
    GDB_REG_FAR_EL1   = 75,
    GDB_REG_TCR_EL1   = 76,
    GDB_REG_SPSR_EL1  = 77,
    GDB_REG_HW_TTBR0  = 78,
    GDB_REG_COUNT     = 79,
    GDB_MAX_PKT_SZ    = 32768,
};

struct vphone_gdb {
    vphone_gdb_ops_t ops;
    void            *ctx;
    int              listen_fd;
    int              bound_port;
    int              wake_pipe[2];
    int              stop_pipe[2];
    pthread_t        thread;
    bool             thread_on;
    atomic_int       stop;
    atomic_int       stop_cpu;
    atomic_int       stop_sig;
    bool             no_ack;
    uint32_t         gen_cpu;
    uint32_t         cont_cpu;
};

static int hex_nibble(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static bool parse_hex_u64(const char *s, size_t len, uint64_t *out) {
    if (!s || !len || len > 16) return false;
    uint64_t v = 0;
    for (size_t i = 0; i < len; i++) {
        int d = hex_nibble(s[i]);
        if (d < 0) return false;
        v = (v << 4) | (uint64_t)d;
    }
    *out = v;
    return true;
}

static void bytes_to_hex(const uint8_t *in, size_t len, char *out) {
    static const char k_hex[] = "0123456789abcdef";
    for (size_t i = 0; i < len; i++) {
        out[i * 2]     = k_hex[(in[i] >> 4) & 0xfU];
        out[i * 2 + 1] = k_hex[in[i] & 0xfU];
    }
    out[len * 2] = '\0';
}

static bool hex_to_bytes(const char *hex, size_t hex_len, uint8_t *out) {
    if ((hex_len & 1U) != 0U) return false;
    for (size_t i = 0; i < hex_len; i += 2) {
        int hi = hex_nibble(hex[i]), lo = hex_nibble(hex[i + 1]);
        if (hi < 0 || lo < 0) return false;
        out[i / 2] = (uint8_t)((hi << 4) | lo);
    }
    return true;
}

static bool write_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t off = 0;
    while (off < len) {
        ssize_t w = write(fd, p + off, len - off);
        if (w < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (w == 0) return false;
        off += (size_t)w;
    }
    return true;
}

static bool gdb_send_packet(int fd, const char *payload) {
    size_t plen = strlen(payload);
    uint8_t sum = 0;
    for (size_t i = 0; i < plen; i++) sum = (uint8_t)(sum + (uint8_t)payload[i]);
    char hdr = '$';
    char tail[4];
    snprintf(tail, sizeof(tail), "#%02x", (unsigned)sum);
    return write_all(fd, &hdr, 1) &&
           (plen == 0 || write_all(fd, payload, plen)) &&
           write_all(fd, tail, 3);
}

static void gdb_drain_pipe(int fd) {
    uint8_t b[32];
    while (read(fd, b, sizeof(b)) > 0) {}
}

static uint32_t gdb_pick_default_cpu(vphone_gdb_t *g) {
    uint32_t cpus[VPHONE_MAX_AP_CPUS];
    uint32_t n = g->ops.list_cpus ? g->ops.list_cpus(cpus, VPHONE_MAX_AP_CPUS, g->ctx) : 0U;
    return n > 0U ? cpus[0] : 0U;
}

static bool gdb_cpu_is_listed(vphone_gdb_t *g, uint32_t cpu_id) {
    uint32_t cpus[VPHONE_MAX_AP_CPUS];
    uint32_t n = g->ops.list_cpus ? g->ops.list_cpus(cpus, VPHONE_MAX_AP_CPUS, g->ctx) : 0U;
    for (uint32_t i = 0; i < n; i++) if (cpus[i] == cpu_id) return true;
    return false;
}

static uint32_t gdb_tid_to_cpu(vphone_gdb_t *g, const char *tid_str, size_t tid_len) {
    if (!tid_str || tid_len == 0) return g->gen_cpu;
    if ((tid_len == 2 && tid_str[0] == '-' && tid_str[1] == '1') ||
        (tid_len == 1 && tid_str[0] == '0')) {
        return gdb_pick_default_cpu(g);
    }
    uint64_t tid = 0;
    if (parse_hex_u64(tid_str, tid_len, &tid) && tid >= 1ULL && tid <= VPHONE_MAX_AP_CPUS) {
        uint32_t cpu = (uint32_t)(tid - 1ULL);
        if (gdb_cpu_is_listed(g, cpu)) return cpu;
    }
    return g->gen_cpu;
}

static void gdb_format_stop_reply(vphone_gdb_t *g, uint32_t cpu_id, int sig, char *out, size_t cap) {
    uint32_t cpus[VPHONE_MAX_AP_CPUS];
    uint32_t n = g->ops.list_cpus ? g->ops.list_cpus(cpus, VPHONE_MAX_AP_CPUS, g->ctx) : 0U;
    if (n == 0U) { cpus[0] = 0U; n = 1U; }
    if (!gdb_cpu_is_listed(g, cpu_id)) cpu_id = cpus[0];

    size_t pos = (size_t)snprintf(out, cap, "T%02xthread:%x;threads:", (unsigned)(sig & 0xff), cpu_id + 1U);
    for (uint32_t i = 0; i < n && pos + 8 < cap; i++) {
        pos += (size_t)snprintf(out + pos, cap - pos, "%s%x", (i == 0U) ? "" : ",", cpus[i] + 1U);
    }
    if (pos + 2 < cap) { out[pos++] = ';'; out[pos] = '\0'; }
}

static bool gdb_format_reg_info(uint32_t idx, char *out, size_t cap) {
    if (idx < 29U) {
        snprintf(out, cap,
                 "name:x%u;bitsize:64;offset:%u;encoding:uint;format:hex;"
                 "set:General Purpose Registers;gcc:%u;dwarf:%u;",
                 idx, idx * 8U, idx, idx);
        return true;
    }
    if (idx == GDB_REG_FP) {
        snprintf(out, cap,
                 "name:fp;alt-name:x29;bitsize:64;offset:%u;encoding:uint;format:hex;"
                 "set:General Purpose Registers;gcc:29;dwarf:29;generic:fp;",
                 29U * 8U);
        return true;
    }
    if (idx == GDB_REG_LR) {
        snprintf(out, cap,
                 "name:lr;alt-name:x30;bitsize:64;offset:%u;encoding:uint;format:hex;"
                 "set:General Purpose Registers;gcc:30;dwarf:30;generic:lr;",
                 30U * 8U);
        return true;
    }
    if (idx == GDB_REG_SP) {
        snprintf(out, cap,
                 "name:sp;bitsize:64;offset:%u;encoding:uint;format:hex;"
                 "set:General Purpose Registers;gcc:31;dwarf:31;generic:sp;",
                 31U * 8U);
        return true;
    }
    if (idx == GDB_REG_PC) {
        snprintf(out, cap,
                 "name:pc;bitsize:64;offset:%u;encoding:uint;format:hex;"
                 "set:General Purpose Registers;gcc:32;dwarf:32;generic:pc;",
                 32U * 8U);
        return true;
    }
    if (idx == GDB_REG_CPSR) {
        snprintf(out, cap,
                 "name:cpsr;bitsize:32;offset:%u;encoding:uint;format:hex;"
                 "set:General Purpose Registers;generic:flags;",
                 33U * 8U);
        return true;
    }
    if (idx >= GDB_REG_V0 && idx < GDB_REG_V0 + 32U) {
        uint32_t vi = idx - GDB_REG_V0;
        uint32_t off = 33U * 8U + 4U + vi * 16U;
        snprintf(out, cap,
                 "name:v%u;bitsize:128;offset:%u;encoding:vector;format:vector-uint8;"
                 "set:Floating Point Registers;gcc:%u;dwarf:%u;",
                 vi, off, 64U + vi, 64U + vi);
        return true;
    }
    uint32_t base_fp = 33U * 8U + 4U + 32U * 16U;
    if (idx == GDB_REG_FPSR) {
        snprintf(out, cap,
                 "name:fpsr;bitsize:32;offset:%u;encoding:uint;format:hex;"
                 "set:Floating Point Registers;", base_fp);
        return true;
    }
    if (idx == GDB_REG_FPCR) {
        snprintf(out, cap,
                 "name:fpcr;bitsize:32;offset:%u;encoding:uint;format:hex;"
                 "set:Floating Point Registers;", base_fp + 4U);
        return true;
    }
    uint32_t base_sys = base_fp + 8U;
    if (idx == GDB_REG_TTBR0_EL1) {
        snprintf(out, cap,
                 "name:ttbr0_el1;bitsize:64;offset:%u;encoding:uint;format:hex;"
                 "set:System Registers;", base_sys);
        return true;
    }
    if (idx == GDB_REG_TTBR1_EL1) {
        snprintf(out, cap,
                 "name:ttbr1_el1;bitsize:64;offset:%u;encoding:uint;format:hex;"
                 "set:System Registers;", base_sys + 8U);
        return true;
    }
    if (idx == GDB_REG_VBAR_EL1) {
        snprintf(out, cap,
                 "name:vbar_el1;bitsize:64;offset:%u;encoding:uint;format:hex;"
                 "set:System Registers;", base_sys + 16U);
        return true;
    }
    if (idx == GDB_REG_TPIDR_EL1) {
        snprintf(out, cap,
                 "name:tpidr_el1;bitsize:64;offset:%u;encoding:uint;format:hex;"
                 "set:System Registers;", base_sys + 24U);
        return true;
    }
    static const char *const extra_names[7] = {
        "sctlr_el1", "elr_el1", "esr_el1", "far_el1", "tcr_el1", "spsr_el1", "hw_ttbr0_el1"
    };
    if (idx >= GDB_REG_SCTLR_EL1 && idx <= GDB_REG_HW_TTBR0) {
        uint32_t ei = idx - GDB_REG_SCTLR_EL1;
        snprintf(out, cap,
                 "name:%s;bitsize:64;offset:%u;encoding:uint;format:hex;"
                 "set:System Registers;", extra_names[ei], base_sys + 32U + ei * 8U);
        return true;
    }
    return false;
}

static size_t gdb_reg_bytes(const vphone_gdb_vcpu_regs_t *r, uint32_t idx, uint8_t out[16]) {
    if (idx <= 30U) { memcpy(out, &r->x[idx], 8); return 8; }
    if (idx == GDB_REG_SP) { memcpy(out, &r->sp, 8); return 8; }
    if (idx == GDB_REG_PC) { memcpy(out, &r->pc, 8); return 8; }
    if (idx == GDB_REG_CPSR) { memcpy(out, &r->cpsr, 4); return 4; }
    if (idx >= GDB_REG_V0 && idx < GDB_REG_V0 + 32U) {
        memcpy(out, r->v[idx - GDB_REG_V0], 16);
        return 16;
    }
    if (idx == GDB_REG_FPSR) { memcpy(out, &r->fpsr, 4); return 4; }
    if (idx == GDB_REG_FPCR) { memcpy(out, &r->fpcr, 4); return 4; }
    if (idx == GDB_REG_TTBR0_EL1) { memcpy(out, &r->ttbr0_el1, 8); return 8; }
    if (idx == GDB_REG_TTBR1_EL1) { memcpy(out, &r->ttbr1_el1, 8); return 8; }
    if (idx == GDB_REG_VBAR_EL1) { memcpy(out, &r->vbar_el1, 8); return 8; }
    if (idx == GDB_REG_TPIDR_EL1) { memcpy(out, &r->tpidr_el1, 8); return 8; }
    if (idx == GDB_REG_SCTLR_EL1) { memcpy(out, &r->sctlr_el1, 8); return 8; }
    if (idx == GDB_REG_ELR_EL1)   { memcpy(out, &r->elr_el1, 8); return 8; }
    if (idx == GDB_REG_ESR_EL1)   { memcpy(out, &r->esr_el1, 8); return 8; }
    if (idx == GDB_REG_FAR_EL1)   { memcpy(out, &r->far_el1, 8); return 8; }
    if (idx == GDB_REG_TCR_EL1)   { memcpy(out, &r->tcr_el1, 8); return 8; }
    if (idx == GDB_REG_SPSR_EL1)  { memcpy(out, &r->spsr_el1, 8); return 8; }
    if (idx == GDB_REG_HW_TTBR0)  { memcpy(out, &r->hw_ttbr0_el1, 8); return 8; }
    return 0;
}

static bool gdb_set_reg_bytes(vphone_gdb_vcpu_regs_t *r, uint32_t idx, const uint8_t *in, size_t len) {
    if (idx <= 30U && len == 8) { memcpy(&r->x[idx], in, 8); return true; }
    if (idx == GDB_REG_SP && len == 8) { memcpy(&r->sp, in, 8); return true; }
    if (idx == GDB_REG_PC && len == 8) { memcpy(&r->pc, in, 8); return true; }
    if (idx == GDB_REG_CPSR && len == 4) { memcpy(&r->cpsr, in, 4); return true; }
    if (idx >= GDB_REG_V0 && idx < GDB_REG_V0 + 32U && len == 16) {
        memcpy(r->v[idx - GDB_REG_V0], in, 16);
        return true;
    }
    if (idx == GDB_REG_FPSR && len == 4) { memcpy(&r->fpsr, in, 4); return true; }
    if (idx == GDB_REG_FPCR && len == 4) { memcpy(&r->fpcr, in, 4); return true; }
    if (idx == GDB_REG_TTBR0_EL1 && len == 8) { memcpy(&r->ttbr0_el1, in, 8); return true; }
    if (idx == GDB_REG_TTBR1_EL1 && len == 8) { memcpy(&r->ttbr1_el1, in, 8); return true; }
    if (idx == GDB_REG_VBAR_EL1 && len == 8) { memcpy(&r->vbar_el1, in, 8); return true; }
    if (idx == GDB_REG_TPIDR_EL1 && len == 8) { memcpy(&r->tpidr_el1, in, 8); return true; }
    return false;
}

static uint32_t gdb_parse_thread_suffix(vphone_gdb_t *g, const char *s) {
    const char *th = strstr(s, ";thread:");
    if (!th) return g->gen_cpu;
    th += 8;
    const char *end = strchr(th, ';');
    size_t tlen = end ? (size_t)(end - th) : strlen(th);
    return gdb_tid_to_cpu(g, th, tlen);
}

/* Wait while guest runs under `c` or `s`, listening for guest stop or Ctrl-C (0x03). */
static bool gdb_wait_running(vphone_gdb_t *g, int cfd) {
    while (!atomic_load_explicit(&g->stop, memory_order_acquire)) {
        struct pollfd pfds[3] = {
            { .fd = g->wake_pipe[0], .events = POLLIN },
            { .fd = g->stop_pipe[0], .events = POLLIN },
            { .fd = cfd,             .events = POLLIN },
        };
        int rc = poll(pfds, 3U, -1);
        if (rc < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (rc == 0) continue;
        if (pfds[0].revents & (POLLIN | POLLHUP | POLLERR)) return false;
        if (pfds[1].revents & POLLIN) {
            gdb_drain_pipe(g->stop_pipe[0]);
            if (g->ops.halt) g->ops.halt(g->ctx);
            char rep[128];
            uint32_t scpu = (uint32_t)atomic_load_explicit(&g->stop_cpu, memory_order_acquire);
            int ssig = atomic_load_explicit(&g->stop_sig, memory_order_acquire);
            gdb_format_stop_reply(g, scpu, ssig ? ssig : 5, rep, sizeof(rep));
            return gdb_send_packet(cfd, rep);
        }
        if (pfds[2].revents & (POLLHUP | POLLERR)) return false;
        if (pfds[2].revents & POLLIN) {
            uint8_t ch = 0;
            ssize_t r = read(cfd, &ch, 1);
            if (r <= 0) return false;
            if (ch == 0x03U) {
                if (g->ops.halt) g->ops.halt(g->ctx);
                char rep[128];
                gdb_format_stop_reply(g, g->gen_cpu, 2, rep, sizeof(rep));
                return gdb_send_packet(cfd, rep);
            }
        }
    }
    return false;
}

static bool gdb_handle_packet(vphone_gdb_t *g, int cfd, const char *pkt, bool *out_disconnect) {
    *out_disconnect = false;
    if (!strcmp(pkt, "QStartNoAckMode")) {
        bool ok = gdb_send_packet(cfd, "OK");
        g->no_ack = true;
        return ok;
    }
    if (!strcmp(pkt, "QThreadSuffixSupported") || !strcmp(pkt, "QListThreadsInStopReply")) {
        return gdb_send_packet(cfd, "OK");
    }
    if (!strncmp(pkt, "qSupported", 10)) {
        return gdb_send_packet(cfd,
            "PacketSize=4000;QStartNoAckMode+;QThreadSuffixSupported+;"
            "QListThreadsInStopReply+;swbreak+;hwbreak-");
    }
    if (!strcmp(pkt, "qHostInfo")) {
        return gdb_send_packet(cfd, "cputype:16777228;cpusubtype:0;ostype:ios;vendor:apple;endian:little;ptrsize:8;");
    }
    if (!strcmp(pkt, "qProcessInfo")) {
        return gdb_send_packet(cfd, "pid:1;endian:little;ptrsize:8;ostype:ios;");
    }
    if (!strcmp(pkt, "qC")) {
        char rep[32];
        snprintf(rep, sizeof(rep), "QC%x", g->gen_cpu + 1U);
        return gdb_send_packet(cfd, rep);
    }
    if (!strcmp(pkt, "qfThreadInfo")) {
        uint32_t cpus[VPHONE_MAX_AP_CPUS];
        uint32_t n = g->ops.list_cpus ? g->ops.list_cpus(cpus, VPHONE_MAX_AP_CPUS, g->ctx) : 0U;
        if (n == 0U) return gdb_send_packet(cfd, "l");
        char rep[128];
        size_t pos = 0;
        rep[pos++] = 'm';
        for (uint32_t i = 0; i < n && pos + 8 < sizeof(rep); i++) {
            pos += (size_t)snprintf(rep + pos, sizeof(rep) - pos, "%s%x", (i == 0U) ? "" : ",", cpus[i] + 1U);
        }
        return gdb_send_packet(cfd, rep);
    }
    if (!strcmp(pkt, "qsThreadInfo")) {
        return gdb_send_packet(cfd, "l");
    }
    if (!strcmp(pkt, "?")) {
        char rep[128];
        gdb_format_stop_reply(g, g->gen_cpu, 5, rep, sizeof(rep));
        return gdb_send_packet(cfd, rep);
    }
    if (pkt[0] == 'H' && (pkt[1] == 'g' || pkt[1] == 'c')) {
        uint32_t cpu = gdb_tid_to_cpu(g, pkt + 2, strlen(pkt + 2));
        if (pkt[1] == 'g') g->gen_cpu = cpu;
        else g->cont_cpu = cpu;
        return gdb_send_packet(cfd, "OK");
    }
    if (!strncmp(pkt, "qRegisterInfo", 13)) {
        uint64_t idx = 0;
        char rep[256];
        if (parse_hex_u64(pkt + 13, strlen(pkt + 13), &idx) &&
            idx < GDB_REG_COUNT && gdb_format_reg_info((uint32_t)idx, rep, sizeof(rep))) {
            return gdb_send_packet(cfd, rep);
        }
        return gdb_send_packet(cfd, "E45");
    }
    if (pkt[0] == 'p') {
        const char *semi = strchr(pkt + 1, ';');
        size_t nlen = semi ? (size_t)(semi - (pkt + 1)) : strlen(pkt + 1);
        uint64_t ridx = 0;
        if (!parse_hex_u64(pkt + 1, nlen, &ridx) || ridx >= GDB_REG_COUNT) {
            return gdb_send_packet(cfd, "E01");
        }
        uint32_t cpu = semi ? gdb_parse_thread_suffix(g, semi) : g->gen_cpu;
        vphone_gdb_vcpu_regs_t regs;
        memset(&regs, 0, sizeof(regs));
        if (!g->ops.read_regs || !g->ops.read_regs(cpu, &regs, g->ctx)) {
            return gdb_send_packet(cfd, "E01");
        }
        uint8_t raw[16];
        size_t nb = gdb_reg_bytes(&regs, (uint32_t)ridx, raw);
        if (!nb) return gdb_send_packet(cfd, "E01");
        char hex[34];
        bytes_to_hex(raw, nb, hex);
        return gdb_send_packet(cfd, hex);
    }
    if (pkt[0] == 'P') {
        const char *eq = strchr(pkt + 1, '=');
        if (!eq) return gdb_send_packet(cfd, "E01");
        uint64_t ridx = 0;
        if (!parse_hex_u64(pkt + 1, (size_t)(eq - (pkt + 1)), &ridx) || ridx >= GDB_REG_COUNT) {
            return gdb_send_packet(cfd, "E01");
        }
        const char *val_s = eq + 1;
        const char *semi = strchr(val_s, ';');
        size_t vlen = semi ? (size_t)(semi - val_s) : strlen(val_s);
        if (vlen == 0 || vlen > 32 || (vlen & 1U)) return gdb_send_packet(cfd, "E01");
        uint8_t raw[16];
        if (!hex_to_bytes(val_s, vlen, raw)) return gdb_send_packet(cfd, "E01");
        uint32_t cpu = semi ? gdb_parse_thread_suffix(g, semi) : g->gen_cpu;
        vphone_gdb_vcpu_regs_t regs;
        memset(&regs, 0, sizeof(regs));
        if (!g->ops.read_regs || !g->ops.write_regs || !g->ops.read_regs(cpu, &regs, g->ctx)) {
            return gdb_send_packet(cfd, "E01");
        }
        if (!gdb_set_reg_bytes(&regs, (uint32_t)ridx, raw, vlen / 2)) return gdb_send_packet(cfd, "E01");
        return gdb_send_packet(cfd, g->ops.write_regs(cpu, &regs, g->ctx) ? "OK" : "E01");
    }
    if (pkt[0] == 'g' && (pkt[1] == '\0' || pkt[1] == ';')) {
        uint32_t cpu = (pkt[1] == ';') ? gdb_parse_thread_suffix(g, pkt + 1) : g->gen_cpu;
        vphone_gdb_vcpu_regs_t regs;
        memset(&regs, 0, sizeof(regs));
        if (!g->ops.read_regs || !g->ops.read_regs(cpu, &regs, g->ctx)) {
            return gdb_send_packet(cfd, "E01");
        }
        uint8_t raw[33 * 8 + 4];
        size_t off = 0;
        for (uint32_t i = 0; i <= 30U; i++) { memcpy(raw + off, &regs.x[i], 8); off += 8; }
        memcpy(raw + off, &regs.sp, 8); off += 8;
        memcpy(raw + off, &regs.pc, 8); off += 8;
        memcpy(raw + off, &regs.cpsr, 4); off += 4;
        char hex[sizeof(raw) * 2 + 1];
        bytes_to_hex(raw, off, hex);
        return gdb_send_packet(cfd, hex);
    }
    if (pkt[0] == 'G') {
        const char *semi = strchr(pkt + 1, ';');
        size_t hlen = semi ? (size_t)(semi - (pkt + 1)) : strlen(pkt + 1);
        const size_t expect = (33 * 8 + 4);
        if (hlen < expect * 2) return gdb_send_packet(cfd, "E01");
        uint8_t raw[33 * 8 + 4];
        if (!hex_to_bytes(pkt + 1, expect * 2, raw)) return gdb_send_packet(cfd, "E01");
        uint32_t cpu = semi ? gdb_parse_thread_suffix(g, semi) : g->gen_cpu;
        vphone_gdb_vcpu_regs_t regs;
        memset(&regs, 0, sizeof(regs));
        if (!g->ops.read_regs || !g->ops.write_regs || !g->ops.read_regs(cpu, &regs, g->ctx)) {
            return gdb_send_packet(cfd, "E01");
        }
        size_t off = 0;
        for (uint32_t i = 0; i <= 30U; i++) { memcpy(&regs.x[i], raw + off, 8); off += 8; }
        memcpy(&regs.sp, raw + off, 8); off += 8;
        memcpy(&regs.pc, raw + off, 8); off += 8;
        memcpy(&regs.cpsr, raw + off, 4);
        return gdb_send_packet(cfd, g->ops.write_regs(cpu, &regs, g->ctx) ? "OK" : "E01");
    }
    if (pkt[0] == 'm') {
        const char *comma = strchr(pkt + 1, ',');
        if (!comma) return gdb_send_packet(cfd, "E01");
        uint64_t addr = 0, len = 0;
        if (!parse_hex_u64(pkt + 1, (size_t)(comma - (pkt + 1)), &addr) ||
            !parse_hex_u64(comma + 1, strlen(comma + 1), &len)) {
            return gdb_send_packet(cfd, "E01");
        }
        if (len == 0) return gdb_send_packet(cfd, "");
        if (len > 8192ULL) len = 8192ULL;
        uint8_t *buf = malloc((size_t)len);
        char *hex = malloc((size_t)len * 2U + 1U);
        if (!buf || !hex) { free(buf); free(hex); return gdb_send_packet(cfd, "E01"); }
        bool ok = g->ops.read_mem && g->ops.read_mem(g->gen_cpu, addr, buf, (size_t)len, g->ctx);
        if (ok) bytes_to_hex(buf, (size_t)len, hex);
        bool sent = gdb_send_packet(cfd, ok ? hex : "E14");
        free(buf); free(hex);
        return sent;
    }
    if (pkt[0] == 'M') {
        const char *comma = strchr(pkt + 1, ',');
        const char *colon = comma ? strchr(comma + 1, ':') : NULL;
        if (!comma || !colon) return gdb_send_packet(cfd, "E01");
        uint64_t addr = 0, len = 0;
        if (!parse_hex_u64(pkt + 1, (size_t)(comma - (pkt + 1)), &addr) ||
            !parse_hex_u64(comma + 1, (size_t)(colon - (comma + 1)), &len)) {
            return gdb_send_packet(cfd, "E01");
        }
        if (len == 0) return gdb_send_packet(cfd, "OK");
        if (len > 8192ULL || strlen(colon + 1) < (size_t)len * 2U) return gdb_send_packet(cfd, "E01");
        uint8_t *buf = malloc((size_t)len);
        if (!buf) return gdb_send_packet(cfd, "E01");
        bool ok = hex_to_bytes(colon + 1, (size_t)len * 2U, buf) &&
                  g->ops.write_mem && g->ops.write_mem(g->gen_cpu, addr, buf, (size_t)len, g->ctx);
        free(buf);
        return gdb_send_packet(cfd, ok ? "OK" : "E14");
    }
    if ((pkt[0] == 'Z' || pkt[0] == 'z') && pkt[1] == '0' && pkt[2] == ',') {
        const char *comma = strchr(pkt + 3, ',');
        if (!comma) return gdb_send_packet(cfd, "E01");
        uint64_t addr = 0;
        if (!parse_hex_u64(pkt + 3, (size_t)(comma - (pkt + 3)), &addr)) return gdb_send_packet(cfd, "E01");
        bool ok = false;
        if (pkt[0] == 'Z' && g->ops.set_sw_bp) ok = g->ops.set_sw_bp(g->gen_cpu, addr, g->ctx);
        else if (pkt[0] == 'z' && g->ops.clr_sw_bp) ok = g->ops.clr_sw_bp(g->gen_cpu, addr, g->ctx);
        return gdb_send_packet(cfd, ok ? "OK" : "E01");
    }
    if (!strcmp(pkt, "vCont?")) {
        return gdb_send_packet(cfd, "vCont;c;C;s;S");
    }
    if (pkt[0] == 'c' || !strncmp(pkt, "vCont;c", 7) || !strncmp(pkt, "vCont;C", 7)) {
        gdb_drain_pipe(g->stop_pipe[0]);
        if (g->ops.release) g->ops.release(g->ctx, false, g->cont_cpu);
        return gdb_wait_running(g, cfd);
    }
    if (pkt[0] == 's' || !strncmp(pkt, "vCont;s", 7) || !strncmp(pkt, "vCont;S", 7)) {
        uint32_t scpu = g->cont_cpu;
        const char *colon = strchr(pkt, ':');
        if (colon) {
            const char *end = strchr(colon + 1, ';');
            scpu = gdb_tid_to_cpu(g, colon + 1, end ? (size_t)(end - (colon + 1)) : strlen(colon + 1));
        }
        gdb_drain_pipe(g->stop_pipe[0]);
        if (g->ops.release) g->ops.release(g->ctx, true, scpu);
        return gdb_wait_running(g, cfd);
    }
    if (pkt[0] == 'D') {
        (void)gdb_send_packet(cfd, "OK");
        *out_disconnect = true;
        return true;
    }
    if (pkt[0] == 'k') {
        if (g->ops.kill_vm) g->ops.kill_vm(g->ctx);
        *out_disconnect = true;
        return true;
    }
    return gdb_send_packet(cfd, "");
}

static void gdb_serve_client(vphone_gdb_t *g, int cfd) {
    int one = 1;
    setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    g->no_ack = false;
    g->gen_cpu = gdb_pick_default_cpu(g);
    g->cont_cpu = g->gen_cpu;

    if (g->ops.halt) g->ops.halt(g->ctx);
    g->gen_cpu = gdb_pick_default_cpu(g);
    g->cont_cpu = g->gen_cpu;

    uint8_t *buf = malloc(GDB_MAX_PKT_SZ + 64);
    if (!buf) {
        if (g->ops.release) g->ops.release(g->ctx, false, 0);
        return;
    }
    size_t blen = 0;
    bool keep_going = true;

    while (keep_going && !atomic_load_explicit(&g->stop, memory_order_acquire)) {
        struct pollfd pfds[2] = {
            { .fd = g->wake_pipe[0], .events = POLLIN },
            { .fd = cfd,             .events = POLLIN },
        };
        int rc = poll(pfds, 2U, -1);
        if (rc < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (rc == 0) continue;
        if (pfds[0].revents & (POLLIN | POLLHUP | POLLERR)) break;
        if (pfds[1].revents & (POLLHUP | POLLERR)) break;
        if (!(pfds[1].revents & POLLIN)) continue;

        if (blen >= GDB_MAX_PKT_SZ) blen = 0;
        ssize_t n = read(cfd, buf + blen, GDB_MAX_PKT_SZ - blen);
        if (n <= 0) break;
        blen += (size_t)n;

        size_t pos = 0;
        while (pos < blen && keep_going) {
            uint8_t ch = buf[pos];
            if (ch == '+' || ch == '-') { pos++; continue; }
            if (ch == 0x03U) {
                pos++;
                if (g->ops.halt) g->ops.halt(g->ctx);
                char rep[128];
                gdb_format_stop_reply(g, g->gen_cpu, 2, rep, sizeof(rep));
                if (!gdb_send_packet(cfd, rep)) { keep_going = false; break; }
                continue;
            }
            if (ch != '$') { pos++; continue; }
            size_t hash = pos + 1;
            while (hash < blen && buf[hash] != '#') hash++;
            if (hash + 2 >= blen) break; /* Incomplete packet */

            uint8_t csum = 0;
            for (size_t i = pos + 1; i < hash; i++) csum = (uint8_t)(csum + buf[i]);
            int h1 = hex_nibble((char)buf[hash + 1]), h2 = hex_nibble((char)buf[hash + 2]);
            uint8_t want = (h1 >= 0 && h2 >= 0) ? (uint8_t)((h1 << 4) | h2) : (uint8_t)(csum ^ 0xffU);

            if (!g->no_ack) {
                char ack = (csum == want) ? '+' : '-';
                if (!write_all(cfd, &ack, 1)) { keep_going = false; break; }
                if (csum != want) { pos = hash + 3; continue; }
            }

            size_t plen = hash - (pos + 1);
            char *pkt = malloc(plen + 1);
            if (!pkt) { keep_going = false; break; }
            size_t out_len = 0;
            for (size_t i = pos + 1; i < hash; i++) {
                if (buf[i] == '}' && i + 1 < hash) {
                    pkt[out_len++] = (char)(buf[++i] ^ 0x20U);
                } else {
                    pkt[out_len++] = (char)buf[i];
                }
            }
            pkt[out_len] = '\0';
            pos = hash + 3;

            bool disc = false;
            bool ok = gdb_handle_packet(g, cfd, pkt, &disc);
            free(pkt);
            if (!ok || disc) { keep_going = false; break; }
        }
        if (pos > 0) {
            if (pos < blen) memmove(buf, buf + pos, blen - pos);
            blen -= pos;
        }
    }

    free(buf);
    if (g->ops.clear_all_sw_bps) g->ops.clear_all_sw_bps(g->ctx);
    if (g->ops.release) g->ops.release(g->ctx, false, 0);
}

static void *gdb_server_thread(void *arg) {
    vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_AUX_EFFICIENCY);
    vphone_gdb_t *g = (vphone_gdb_t *)arg;
    while (!atomic_load_explicit(&g->stop, memory_order_acquire)) {
        struct pollfd pfds[2] = {
            { .fd = g->wake_pipe[0], .events = POLLIN },
            { .fd = g->listen_fd,    .events = POLLIN },
        };
        int rc = poll(pfds, 2U, -1);
        if (rc < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (rc == 0) continue;
        if (pfds[0].revents & (POLLIN | POLLHUP | POLLERR)) break;
        if (pfds[1].revents & POLLIN) {
            int cfd = accept(g->listen_fd, NULL, NULL);
            if (cfd >= 0) {
                (void)fcntl(cfd, F_SETFD, FD_CLOEXEC);
                gdb_serve_client(g, cfd);
                close(cfd);
            }
        }
    }
    return NULL;
}

vphone_gdb_t *vphone_gdb_create(int port, const vphone_gdb_ops_t *ops, void *ctx) {
    if (port < 0 || port > 65535 || !ops) return NULL;
    int lfd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (lfd < 0) return NULL;
    (void)fcntl(lfd, F_SETFD, FD_CLOEXEC);
    int one = 1;
    setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

    struct sockaddr_in sin;
    memset(&sin, 0, sizeof(sin));
    sin.sin_len = (uint8_t)sizeof(sin);
    sin.sin_family = AF_INET;
    sin.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    sin.sin_port = htons((uint16_t)port);
    if (bind(lfd, (struct sockaddr *)&sin, sizeof(sin)) != 0 || listen(lfd, 2) != 0) {
        close(lfd);
        return NULL;
    }
    socklen_t slen = sizeof(sin);
    if (getsockname(lfd, (struct sockaddr *)&sin, &slen) != 0) {
        close(lfd);
        return NULL;
    }

    vphone_gdb_t *g = calloc(1, sizeof(*g));
    if (!g) { close(lfd); return NULL; }
    g->ops = *ops;
    g->ctx = ctx;
    g->listen_fd = lfd;
    g->bound_port = (int)ntohs(sin.sin_port);
    g->wake_pipe[0] = g->wake_pipe[1] = -1;
    g->stop_pipe[0] = g->stop_pipe[1] = -1;

    if (pipe(g->wake_pipe) != 0 || pipe(g->stop_pipe) != 0) {
        if (g->wake_pipe[0] >= 0) close(g->wake_pipe[0]);
        if (g->wake_pipe[1] >= 0) close(g->wake_pipe[1]);
        if (g->stop_pipe[0] >= 0) close(g->stop_pipe[0]);
        if (g->stop_pipe[1] >= 0) close(g->stop_pipe[1]);
        close(lfd);
        free(g);
        return NULL;
    }
    for (int i = 0; i < 2; i++) {
        (void)fcntl(g->wake_pipe[i], F_SETFD, FD_CLOEXEC);
        (void)fcntl(g->stop_pipe[i], F_SETFD, FD_CLOEXEC);
        int fl1 = fcntl(g->wake_pipe[i], F_GETFL, 0);
        if (fl1 >= 0) fcntl(g->wake_pipe[i], F_SETFL, fl1 | O_NONBLOCK);
        int fl2 = fcntl(g->stop_pipe[i], F_GETFL, 0);
        if (fl2 >= 0) fcntl(g->stop_pipe[i], F_SETFL, fl2 | O_NONBLOCK);
    }

    if (pthread_create(&g->thread, NULL, gdb_server_thread, g) != 0) {
        close(g->wake_pipe[0]); close(g->wake_pipe[1]);
        close(g->stop_pipe[0]); close(g->stop_pipe[1]);
        close(lfd);
        free(g);
        return NULL;
    }
    g->thread_on = true;
    return g;
}

int vphone_gdb_get_port(const vphone_gdb_t *gdb) {
    return gdb ? gdb->bound_port : -1;
}

void vphone_gdb_notify_stop(vphone_gdb_t *gdb, uint32_t cpu_id, int sig) {
    if (!gdb) return;
    atomic_store_explicit(&gdb->stop_cpu, (int)cpu_id, memory_order_release);
    atomic_store_explicit(&gdb->stop_sig, sig, memory_order_release);
    if (gdb->stop_pipe[1] >= 0) {
        uint8_t b = 1;
        ssize_t ignored = write(gdb->stop_pipe[1], &b, 1);
        (void)ignored;
    }
}

void vphone_gdb_destroy(vphone_gdb_t *gdb) {
    if (!gdb) return;
    atomic_store_explicit(&gdb->stop, 1, memory_order_release);
    if (gdb->wake_pipe[1] >= 0) {
        uint8_t b = 1;
        ssize_t ignored = write(gdb->wake_pipe[1], &b, 1);
        (void)ignored;
    }
    if (gdb->thread_on) {
        pthread_join(gdb->thread, NULL);
        gdb->thread_on = false;
    }
    if (gdb->listen_fd >= 0) close(gdb->listen_fd);
    if (gdb->wake_pipe[0] >= 0) close(gdb->wake_pipe[0]);
    if (gdb->wake_pipe[1] >= 0) close(gdb->wake_pipe[1]);
    if (gdb->stop_pipe[0] >= 0) close(gdb->stop_pipe[0]);
    if (gdb->stop_pipe[1] >= 0) close(gdb->stop_pipe[1]);
    free(gdb);
}
