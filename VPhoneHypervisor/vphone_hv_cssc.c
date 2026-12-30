#define _DARWIN_C_SOURCE
#include "vphone_hv_cssc.h"

#include <stdio.h>
#include <string.h>

/*
 * Entered from vector 8 (synchronous, from a program), with interrupts masked, SP on the exception stack
 * and every register the program's. The kernel's handler begins with the same push, so it is entered one
 * instruction in.
 *
 * The program's page may go away between the exception and the read of the instruction: the kernel clears
 * the access flag of a page to see whether it is in use, on any CPU, at any time. The read then faults
 * inside the kernel, on vector 4. That vector recognizes the one instruction by its address, puts the first
 * exception back and hands it to the kernel, which reads the page in.
 */
__asm__(
    ".section __TEXT,__const\n"
    ".p2align 5\n"
    ".globl _vphone_hv_cssc_code, _vphone_hv_cssc_read, _vphone_hv_cssc_fault, _vphone_hv_cssc_to_kernel\n"
    ".globl _vphone_hv_cssc_to_fault_handler, _vphone_hv_cssc_to_program, _vphone_hv_cssc_end\n"
    ".globl _vphone_hv_cssc_nopac_pop, _vphone_hv_cssc_nopac_to_entry, _vphone_hv_cssc_nopac_return\n"
    ".globl _vphone_hv_cssc_nopac_end\n"
    ".alt_entry _vphone_hv_cssc_to_kernel\n"
    ".alt_entry _vphone_hv_cssc_read\n"
    ".alt_entry _vphone_hv_cssc_to_program\n"
    ".alt_entry _vphone_hv_cssc_fault\n"
    ".alt_entry _vphone_hv_cssc_to_fault_handler\n"
    ".alt_entry _vphone_hv_cssc_end\n"
    ".alt_entry _vphone_hv_cssc_nopac_pop\n"
    ".alt_entry _vphone_hv_cssc_nopac_to_entry\n"
    ".alt_entry _vphone_hv_cssc_nopac_return\n"
    ".alt_entry _vphone_hv_cssc_nopac_end\n"

    "_vphone_hv_cssc_code:\n"
    "    stp   x0, x1, [sp, #-16]!\n"
    "    mrs   x0, esr_el1\n"
    "    mov   x1, #0x2000000\n"            /* undefined instruction: class 0, 32-bit instruction */
    "    cmp   x0, x1\n"
    "    b.eq  Lundefined\n"
    "_vphone_hv_cssc_to_kernel:\n"
    "Lkernel:\n"
    "    b     .\n"                         /* vector 8's handler, after its push */

    "Lundefined:\n"
    "    mrs   x0, elr_el1\n"
    "    mrs   x1, spsr_el1\n"
    "    tbnz  x1, #21, Lkernel\n" /* single-stepped: the debugger counts it */
    "    stur  x18, [sp, #-8]\n"
    "_vphone_hv_cssc_read:\n"
    "Lread:\n"
    "    ldtr  w1, [x0]\n"

    /* sp: x0 to x30, then zero for register 31. */
    "    sub   sp, sp, #0x100\n"
    "    stp   x2, x3, [sp, #0x10]\n"
    "    stp   x4, x5, [sp, #0x20]\n"

    /* w3: 0 smax, 1 umax, 2 smin, 3 umin, +4 with an immediate; 8 ctz, 9 cnt, 10 abs. */
    "    ubfx  w3, w1, #10, #6\n"
    "    ubfx  w2, w1, #16, #15\n"
    "    mov   w4, #0x5ac0\n"
    "    cmp   w2, w4\n"
    "    b.ne  1f\n"
    "    sub   w4, w3, #6\n"
    "    add   w3, w3, #2\n"
    "    cmp   w4, #2\n"
    "    b     2f\n"
    "1:  ubfx  w2, w1, #21, #10\n"
    "    sub   w3, w3, #0x18\n"
    "    cmp   w2, #0xd6\n"
    "    ccmp  w3, #3, #2, eq\n"
    "    b.ls  3f\n"
    "    ubfx  w2, w1, #18, #13\n"
    "    sub   w4, w2, #0x470\n"
    "    add   w3, w4, #4\n"
    "    cmp   w4, #3\n"
    "2:  b.ls  3f\n"
    "    ldp   x2, x3, [sp, #0x10]\n"
    "    ldp   x4, x5, [sp, #0x20]\n"
    "    add   sp, sp, #0x100\n"
    "    b     Lkernel\n"

    "3:  stp   x6, x7, [sp, #0x30]\n"
    "    stp   x8, x9, [sp, #0x40]\n"
    "    stp   x10, x11, [sp, #0x50]\n"
    "    stp   x12, x13, [sp, #0x60]\n"
    "    stp   x14, x15, [sp, #0x70]\n"
    "    stp   x16, x17, [sp, #0x80]\n"
    "    stp   x18, x19, [sp, #0x90]\n"
    "    stp   x20, x21, [sp, #0xa0]\n"
    "    stp   x22, x23, [sp, #0xb0]\n"
    "    stp   x24, x25, [sp, #0xc0]\n"
    "    stp   x26, x27, [sp, #0xd0]\n"
    "    stp   x28, x29, [sp, #0xe0]\n"
    "    stp   x30, xzr, [sp, #0xf0]\n"
    "    ldp   x4, x5, [sp, #0x100]\n"
    "    stp   x4, x5, [sp]\n"
    "    ubfx  w4, w1, #5, #5\n"
    "    ldr   x4, [sp, x4, lsl #3]\n"
    "    tbnz  w3, #3, Lunary\n"

    /* The greater and the lesser of x4 and x5, signed and unsigned; then the one that was asked for. */
    "    tbnz  w3, #2, 4f\n"
    "    ubfx  w5, w1, #16, #5\n"
    "    ldr   x5, [sp, x5, lsl #3]\n"
    "    b     5f\n"
    "4:  sbfx  x5, x1, #10, #8\n"
    "    and   x6, x5, #0xff\n"
    "    tst   w3, #1\n"
    "    csel  x5, x6, x5, ne\n"
    "5:  tbnz  w1, #31, 6f\n"
    "    sxtw  x6, w4\n"
    "    sxtw  x7, w5\n"
    "    mov   w4, w4\n"
    "    mov   w5, w5\n"
    "    tst   w3, #1\n"
    "    csel  x4, x4, x6, ne\n"
    "    csel  x5, x5, x7, ne\n"
    "6:  cmp   x4, x5\n"
    "    csel  x6, x4, x5, gt\n"
    "    csel  x7, x5, x4, gt\n"
    "    csel  x8, x4, x5, hi\n"
    "    csel  x9, x5, x4, hi\n"
    "    tst   w3, #1\n"
    "    csel  x6, x8, x6, ne\n"
    "    csel  x7, x9, x7, ne\n"
    "    tst   w3, #2\n"
    "    csel  x6, x7, x6, ne\n"
    "    b     Lstore\n"

    "Lunary:\n"
    "    cmp   w3, #9\n"
    "    b.hi  Labs\n"
    "    b.lo  Lctz\n"
    /* The bits of each pair, of each four and of each byte; then all bytes added up in the top one. */
    "    tbnz  w1, #31, 7f\n"
    "    mov   w4, w4\n"
    "7:  lsr   x5, x4, #1\n"
    "    and   x5, x5, #0x5555555555555555\n"
    "    sub   x4, x4, x5\n"
    "    and   x5, x4, #0x3333333333333333\n"
    "    lsr   x4, x4, #2\n"
    "    and   x4, x4, #0x3333333333333333\n"
    "    add   x4, x4, x5\n"
    "    add   x4, x4, x4, lsr #4\n"
    "    and   x4, x4, #0x0f0f0f0f0f0f0f0f\n"
    "    mov   x5, #0x0101010101010101\n"
    "    mul   x4, x4, x5\n"
    "    lsr   x6, x4, #56\n"
    "    b     Lstore\n"

    "Lctz:\n"
    "    rbit  x6, x4\n"
    "    rbit  w7, w4\n"
    "    clz   x6, x6\n"
    "    clz   w7, w7\n"
    "    b     8f\n"
    "Labs:\n"
    "    cmp   x4, #0\n"
    "    cneg  x6, x4, lt\n"
    "    cmp   w4, #0\n"
    "    cneg  w7, w4, lt\n"
    "8:  tst   w1, #0x80000000\n"
    "    csel  x6, x6, x7, ne\n"

    "Lstore:\n"
    "    tbnz  w1, #31, 9f\n"
    "    mov   w6, w6\n"
    "9:  and   w5, w1, #0x1f\n"
    "    str   x6, [sp, x5, lsl #3]\n"
    "    add   x0, x0, #4\n"
    "    msr   elr_el1, x0\n"
    "    ldp   x2, x3, [sp, #0x10]\n"
    "    ldp   x4, x5, [sp, #0x20]\n"
    "    ldp   x6, x7, [sp, #0x30]\n"
    "    ldp   x8, x9, [sp, #0x40]\n"
    "    ldp   x10, x11, [sp, #0x50]\n"
    "    ldp   x12, x13, [sp, #0x60]\n"
    "    ldp   x14, x15, [sp, #0x70]\n"
    "    ldp   x16, x17, [sp, #0x80]\n"
    "    ldp   x18, x19, [sp, #0x90]\n"
    "    ldp   x20, x21, [sp, #0xa0]\n"
    "    ldp   x22, x23, [sp, #0xb0]\n"
    "    ldp   x24, x25, [sp, #0xc0]\n"
    "    ldp   x26, x27, [sp, #0xd0]\n"
    "    ldp   x28, x29, [sp, #0xe0]\n"
    "    ldr   x30, [sp, #0xf0]\n"
    "    sub   x0, sp, #8\n"
    "    add   sp, sp, #0x110\n"
    "_vphone_hv_cssc_to_program:\n"
    "    b     .\n"                         /* x0 and x1 from x0 + 8, then the return */

    /* Vector 4 (synchronous, from the kernel on the exception stack). The kernel's handler gives up x18
     * first and uses no stack before it has checked it, so neither does this. */
    "_vphone_hv_cssc_fault:\n"
    "    mrs   x18, elr_el1\n"
    "    msr   elr_el1, x19\n"
    "    adr   x19, Lread\n"
    "    cmp   x18, x19\n"
    "    mrs   x19, elr_el1\n"
    "    msr   elr_el1, x18\n"
    "    b.eq  10f\n"
    "_vphone_hv_cssc_to_fault_handler:\n"
    "    b     .\n"                         /* vector 4's handler */
    /* x0 and x1 still hold what the first exception left in ELR and SPSR. */
    "10: ldur  x18, [sp, #-8]\n"
    "    msr   elr_el1, x0\n"
    "    msr   spsr_el1, x1\n"
    "    mov   x1, #0x2000000\n"
    "    msr   esr_el1, x1\n"
    "    b     Lkernel\n"
    "_vphone_hv_cssc_end:\n"

    /* Only behind the table for programs without pointer authentication: its ways to the kernel and back.
     * Nothing was changed on the way in, so the plain return is right. */
    "_vphone_hv_cssc_nopac_pop:\n"
    "    ldp   x0, x1, [sp], #16\n"
    "_vphone_hv_cssc_nopac_to_entry:\n"
    "    b     .\n"                         /* vector 8, second word */
    "_vphone_hv_cssc_nopac_return:\n"
    "    ldp   x0, x1, [x0, #8]\n"
    "    eret\n"
    "_vphone_hv_cssc_nopac_end:\n"
    ".text\n"
);

/* Vector 0 (synchronous, from the kernel on a thread's stack), on the exception stack. The kernel's handler
 * begins with the same push, so it is entered one instruction in, with x0 and x1 as they came. */
__asm__(
    ".section __TEXT,__const\n"
    ".p2align 5\n"
    ".globl _vphone_hv_read_guard_code, _vphone_hv_read_guard_read, _vphone_hv_read_guard_to_kernel\n"
    ".globl _vphone_hv_read_guard_resume, _vphone_hv_read_guard_end\n"
    ".alt_entry _vphone_hv_read_guard_read\n"
    ".alt_entry _vphone_hv_read_guard_to_kernel\n"
    ".alt_entry _vphone_hv_read_guard_resume\n"
    ".alt_entry _vphone_hv_read_guard_end\n"
    "_vphone_hv_read_guard_code:\n"
    "    stp   x0, x1, [sp, #-16]!\n"
    "    mrs   x0, elr_el1\n"
    "_vphone_hv_read_guard_read:\n"
    "    adr   x1, .\n"                    /* the read */
    "    cmp   x0, x1\n"
    "    b.eq  1f\n"
    "    ldp   x0, x1, [sp]\n"
    "_vphone_hv_read_guard_to_kernel:\n"
    "    b     .\n"                        /* vector 0's handler, after its push */
    "_vphone_hv_read_guard_resume:\n"
    "1:  adr   x0, .\n"                    /* where to go on without the read */
    "    msr   elr_el1, x0\n"
    "    ldp   x0, x1, [sp], #16\n"
    "    eret\n"
    "_vphone_hv_read_guard_end:\n"
    ".text\n"
);

enum {
    VECTOR_SLOT_WORDS = 32,
    VECTOR_TABLE_BYTES = 0x800,
    SLOT_KERNEL_FAULT = 0,
    SLOT_FAULT = 4,
    SLOT_PROGRAM = 8,
    INSN_NOP = 0xd503201fU,
    INSN_PUSH_X0_X1 = 0xa9bf07e0U, /* stp x0, x1, [sp, #-16]! */
    INSN_GIVE_UP_X18 = 0xd5384032U, /* mrs x18, elr_el1 */
    INSN_NOPAC_FAULT = 0xd40a0c82U, /* hvc #0x5064: vector 4 of the VMM's table */
};

static uint32_t word_at(const uint8_t *text, size_t off) {
    uint32_t w = 0;
    memcpy(&w, text + off, 4);
    return w;
}

/* Where an unconditional branch at `off` leads, or SIZE_MAX. */
static size_t branch_target(const uint8_t *text, size_t size, size_t off) {
    uint32_t w = word_at(text, off);
    if ((w >> 26) != 5U) return SIZE_MAX;
    int64_t to = (int64_t)off + (int64_t)((int32_t)(w << 6) >> 6) * 4;
    return (to >= 0 && (uint64_t)to + 4U <= size) ? (size_t)to : SIZE_MAX;
}

static bool encode_branch(size_t from, size_t to, uint32_t *out) {
    int64_t rel = ((int64_t)to - (int64_t)from) / 4;
    if (rel < -(1LL << 25) || rel >= (1LL << 25)) return false;
    *out = 0x14000000U | ((uint32_t)rel & 0x03ffffffU);
    return true;
}

/* `adr` in the register that `insn` names. */
static bool encode_adr(uint32_t insn, size_t from, size_t to, uint32_t *out) {
    int64_t rel = (int64_t)to - (int64_t)from;
    if (rel < -(1LL << 20) || rel >= (1LL << 20)) return false;
    *out = 0x10000000U | (((uint32_t)rel & 3U) << 29) | ((((uint32_t)rel >> 2) & 0x7ffffU) << 5) | (insn & 0x1fU);
    return true;
}

/* The kernel's vectors: the four entries from a program branch to handlers that push x0 and x1, and the
 * rest of each slot is padding. */
static bool is_vector_table(const uint8_t *text, size_t size, size_t off) {
    for (size_t slot = 8; slot < 12; slot++) {
        size_t handler = branch_target(text, size, off + slot * VECTOR_SLOT_WORDS * 4U);
        if (handler == SIZE_MAX || word_at(text, handler) != INSN_PUSH_X0_X1) return false;
        for (size_t i = 1; i < VECTOR_SLOT_WORDS; i++)
            if (word_at(text, off + (slot * VECTOR_SLOT_WORDS + i) * 4U) != INSN_NOP) return false;
    }
    size_t fault = branch_target(text, size, off + SLOT_FAULT * VECTOR_SLOT_WORDS * 4U);
    return fault != SIZE_MAX && word_at(text, fault) == INSN_GIVE_UP_X18;
}

/* The only vector table in the text, or SIZE_MAX. */
static size_t find_vector_table(const uint8_t *text, size_t size) {
    size_t table = SIZE_MAX;
    for (size_t o = 0; o + VECTOR_TABLE_BYTES <= size; o += VECTOR_TABLE_BYTES) {
        if (!is_vector_table(text, size, o)) continue;
        if (table != SIZE_MAX) return SIZE_MAX;
        table = o;
    }
    return table;
}

static bool find_cave(const uint8_t *text, size_t size, size_t bytes, size_t *out) {
    for (size_t o = size >= bytes ? (size - bytes) & ~(size_t)31 : 0; o >= size / 2 && o > 0; o -= 32) {
        size_t k = 0;
        while (k < bytes && text[o + k] == 0) k++;
        if (k == bytes) { *out = o; return true; }
    }
    return false;
}

bool vphone_hv_cssc_install(uint8_t *text, size_t size, size_t eret_off) {
    const size_t bytes = (size_t)(vphone_hv_cssc_end - vphone_hv_cssc_code) * 4U;
    const size_t table = find_vector_table(text, size);
    size_t cave = 0;
    if (table == SIZE_MAX || !find_cave(text, size, bytes, &cave)) return false;

    const size_t program_slot = table + SLOT_PROGRAM * VECTOR_SLOT_WORDS * 4U;
    const size_t fault_slot = table + SLOT_FAULT * VECTOR_SLOT_WORDS * 4U;
#define IN_CAVE(label) (cave + (size_t)((label) - vphone_hv_cssc_code) * 4U)
    const struct { size_t from, to; } branches[] = {
        {IN_CAVE(vphone_hv_cssc_to_kernel), branch_target(text, size, program_slot) + 4U},
        {IN_CAVE(vphone_hv_cssc_to_fault_handler), branch_target(text, size, fault_slot)},
        {IN_CAVE(vphone_hv_cssc_to_program), eret_off},
        {fault_slot, IN_CAVE(vphone_hv_cssc_fault)},
        {program_slot, cave},
    };
#undef IN_CAVE
    enum { BRANCHES = sizeof(branches) / sizeof(branches[0]) };
    uint32_t encoded[BRANCHES];
    for (size_t i = 0; i < BRANCHES; i++)
        if (!encode_branch(branches[i].from, branches[i].to, &encoded[i])) return false;
    memcpy(text + cave, vphone_hv_cssc_code, bytes);
    for (size_t i = 0; i < BRANCHES; i++) memcpy(text + branches[i].from, &encoded[i], 4);
    return true;
}

// MARK: - Reads Of A Program's Instruction Inside The Kernel

size_t vphone_hv_read_guard_bytes(void) { return (size_t)(vphone_hv_read_guard_end - vphone_hv_read_guard_code) * 4U; }

bool vphone_hv_read_guard_install(uint8_t *text, size_t size, size_t at, size_t read_off, size_t resume_off) {
    const size_t table = find_vector_table(text, size), bytes = vphone_hv_read_guard_bytes();
    if (table == SIZE_MAX || (at & 3U) || at > size || size - at < bytes) return false;
    const size_t slot = table + SLOT_KERNEL_FAULT * VECTOR_SLOT_WORDS * 4U, handler = branch_target(text, size, slot);
    if (handler == SIZE_MAX || word_at(text, handler) != INSN_PUSH_X0_X1) return false;
#define IN_GUARD(label) (at + (size_t)((label) - vphone_hv_read_guard_code) * 4U)
    uint32_t to_code, to_kernel, read, resume;
    if (!encode_branch(slot, at, &to_code) ||
        !encode_branch(IN_GUARD(vphone_hv_read_guard_to_kernel), handler + 4U, &to_kernel) ||
        !encode_adr(*vphone_hv_read_guard_read, IN_GUARD(vphone_hv_read_guard_read), read_off, &read) ||
        !encode_adr(*vphone_hv_read_guard_resume, IN_GUARD(vphone_hv_read_guard_resume), resume_off, &resume)) return false;
    memcpy(text + at, vphone_hv_read_guard_code, bytes);
    memcpy(text + IN_GUARD(vphone_hv_read_guard_to_kernel), &to_kernel, 4);
    memcpy(text + IN_GUARD(vphone_hv_read_guard_read), &read, 4);
    memcpy(text + IN_GUARD(vphone_hv_read_guard_resume), &resume, 4);
    memcpy(text + slot, &to_code, 4);
#undef IN_GUARD
    return true;
}

// MARK: - Programs Without Pointer Authentication

#define BEHIND_TABLE(label) (VECTOR_TABLE_BYTES + (size_t)((label) - vphone_hv_cssc_code) * 4U)

size_t vphone_hv_cssc_nopac_bytes(void) { return (size_t)(vphone_hv_cssc_nopac_end - vphone_hv_cssc_code) * 4U; }

static void put_branch(uint8_t *table, size_t from, size_t to) {
    uint32_t w = 0;
    (void)encode_branch(from, to, &w); /* never out of reach: both are in the table or right behind it */
    memcpy(table + from, &w, 4);
}

void vphone_hv_cssc_put_nopac(uint8_t *table) {
    const uint32_t fault = INSN_NOPAC_FAULT;
    memcpy(table + VECTOR_TABLE_BYTES, vphone_hv_cssc_code, vphone_hv_cssc_nopac_bytes());
    put_branch(table, BEHIND_TABLE(vphone_hv_cssc_to_kernel), BEHIND_TABLE(vphone_hv_cssc_nopac_pop));
    put_branch(table, BEHIND_TABLE(vphone_hv_cssc_nopac_to_entry), SLOT_PROGRAM * VECTOR_SLOT_WORDS * 4U + 4U);
    put_branch(table, BEHIND_TABLE(vphone_hv_cssc_to_program), BEHIND_TABLE(vphone_hv_cssc_nopac_return));
    memcpy(table + BEHIND_TABLE(vphone_hv_cssc_to_fault_handler), &fault, 4);
}

bool vphone_hv_cssc_has_nopac(const uint8_t *table) {
    /* Up to its first place to fill in, and the end. */
    const size_t head = (size_t)(vphone_hv_cssc_to_kernel - vphone_hv_cssc_code) * 4U;
    const size_t tail = (size_t)(vphone_hv_cssc_nopac_end - vphone_hv_cssc_nopac_return) * 4U;
    return !memcmp(table + VECTOR_TABLE_BYTES, vphone_hv_cssc_code, head) &&
           !memcmp(table + BEHIND_TABLE(vphone_hv_cssc_nopac_return), vphone_hv_cssc_nopac_return, tail);
}

void vphone_hv_cssc_arm_nopac(uint8_t *table, const uint32_t *entry, size_t words) {
    const size_t slot = SLOT_PROGRAM * VECTOR_SLOT_WORDS * 4U;
    memcpy(table + slot + 4U, entry, words * 4U);
    put_branch(table, slot, VECTOR_TABLE_BYTES);
    put_branch(table, SLOT_FAULT * VECTOR_SLOT_WORDS * 4U, BEHIND_TABLE(vphone_hv_cssc_fault));
}
