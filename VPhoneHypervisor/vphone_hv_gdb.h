#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct {
    bool     valid;
    uint64_t x[31]; /* x0..x28, fp(x29), lr(x30) */
    uint64_t sp;
    uint64_t pc;
    uint32_t cpsr;
    uint8_t  v[32][16]; /* v0..v31 (128-bit little-endian) */
    uint32_t fpsr;
    uint32_t fpcr;
    uint64_t ttbr0_el1;
    uint64_t ttbr1_el1;
    uint64_t vbar_el1;
    uint64_t tpidr_el1;
    uint64_t sctlr_el1;
    uint64_t elr_el1;
    uint64_t esr_el1;
    uint64_t far_el1;
    uint64_t tcr_el1;
    uint64_t spsr_el1;
    uint64_t hw_ttbr0_el1;
} vphone_gdb_vcpu_regs_t;

typedef struct {
    void     (*halt)(void *ctx);
    void     (*release)(void *ctx, bool single_step, uint32_t step_cpu);
    uint32_t (*list_cpus)(uint32_t *out_cpu_ids, uint32_t max_cpus, void *ctx);
    bool     (*read_regs)(uint32_t cpu_id, vphone_gdb_vcpu_regs_t *out, void *ctx);
    bool     (*write_regs)(uint32_t cpu_id, const vphone_gdb_vcpu_regs_t *in, void *ctx);
    bool     (*read_mem)(uint32_t cpu_id, uint64_t addr, uint8_t *buf, size_t len, void *ctx);
    bool     (*write_mem)(uint32_t cpu_id, uint64_t addr, const uint8_t *buf, size_t len, void *ctx);
    bool     (*set_sw_bp)(uint32_t cpu_id, uint64_t addr, void *ctx);
    bool     (*clr_sw_bp)(uint32_t cpu_id, uint64_t addr, void *ctx);
    void     (*clear_all_sw_bps)(void *ctx);
    void     (*kill_vm)(void *ctx);
} vphone_gdb_ops_t;

typedef struct vphone_gdb vphone_gdb_t;

/* Create and bind GDB RSP server on 127.0.0.1:<port> (port == 0 for ephemeral).
 * Returns NULL if bind/listen/thread creation fails. */
vphone_gdb_t *vphone_gdb_create(int port, const vphone_gdb_ops_t *ops, void *ctx);
int           vphone_gdb_get_port(const vphone_gdb_t *gdb);
void          vphone_gdb_notify_stop(vphone_gdb_t *gdb, uint32_t cpu_id, int sig);
void          vphone_gdb_destroy(vphone_gdb_t *gdb);
