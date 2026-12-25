/* The scalar CSSC code of the kernel's vectors, run in this process: the accesses to system registers are
 * replaced by loads and stores, and the three ways out lead back here. Neither a guest nor the hypervisor
 * entitlement is needed. The results are compared with plain C that goes by the architecture's description. */
#define _DARWIN_C_SOURCE
#include "../vphone_hv_cssc.h"

#include <assert.h>
#include <libkern/OSCacheControl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

// MARK: - Running The Code

enum { TO_KERNEL = 1, TO_FAULT_HANDLER, TO_PROGRAM, GUARD_TO_KERNEL, GUARD_TO_RESUME };
enum { ELR_LITERAL = 1000, SPSR_LITERAL = 1002, ESR_LITERAL = 1004, EXIT_LITERAL = 1006, X16_LITERAL = 1008,
       GUARD = 800, GUARD_ENTRY = 888, ENTRY = 890, FAULT_ENTRY = 892, EXITS = 900 }; /* words */
enum { REG_X18 = 18, WORDS = 1024, STACK = 0x4000 };
static const uint64_t k_undefined = 0x2000000ULL;

typedef struct { uint64_t x[31], sp, pc; } cpu_t;
static cpu_t g_cpu __attribute__((used));
static uint32_t *g_code;
static uint8_t g_stack[STACK] __attribute__((aligned(16)));
static uint64_t g_host[13] __attribute__((used)); /* the registers of the caller of enter() */

void enter(void);
void leave(void);

__asm__(
    ".text\n.p2align 2\n.globl _enter, _leave\n"
    "_enter:\n"
    "    adrp x9, _g_host@PAGE\n    add x9, x9, _g_host@PAGEOFF\n"
    "    stp x19, x20, [x9]\n    stp x21, x22, [x9, #16]\n    stp x23, x24, [x9, #32]\n    stp x25, x26, [x9, #48]\n"
    "    stp x27, x28, [x9, #64]\n    stp x29, x30, [x9, #80]\n    mov x10, sp\n    str x10, [x9, #96]\n"
    "    adrp x30, _g_cpu@PAGE\n    add x30, x30, _g_cpu@PAGEOFF\n"
    "    ldr x16, [x30, #248]\n    mov sp, x16\n"
    "    ldp x0, x1, [x30]\n    ldp x2, x3, [x30, #16]\n    ldp x4, x5, [x30, #32]\n    ldp x6, x7, [x30, #48]\n"
    "    ldp x8, x9, [x30, #64]\n    ldp x10, x11, [x30, #80]\n    ldp x12, x13, [x30, #96]\n    ldp x14, x15, [x30, #112]\n"
    "    ldp x16, x17, [x30, #128]\n    ldr x19, [x30, #152]\n    ldp x20, x21, [x30, #160]\n    ldp x22, x23, [x30, #176]\n"
    "    ldp x24, x25, [x30, #192]\n    ldp x26, x27, [x30, #208]\n    ldp x28, x29, [x30, #224]\n"
    /* Over an entry stub, which loads x16. */
    "    ldr x16, [x30, #256]\n    ldr x30, [x30, #240]\n    br x16\n"
    /* From an exit stub: x16 and x17 are on the stack, x17 is the way out. */
    "_leave:\n"
    "    adrp x16, _g_cpu@PAGE\n    add x16, x16, _g_cpu@PAGEOFF\n    str x17, [x16, #256]\n"
    "    stp x0, x1, [x16]\n    stp x2, x3, [x16, #16]\n    stp x4, x5, [x16, #32]\n    stp x6, x7, [x16, #48]\n"
    "    stp x8, x9, [x16, #64]\n    stp x10, x11, [x16, #80]\n    stp x12, x13, [x16, #96]\n    stp x14, x15, [x16, #112]\n"
    "    stp x18, x19, [x16, #144]\n    stp x20, x21, [x16, #160]\n    stp x22, x23, [x16, #176]\n"
    "    stp x24, x25, [x16, #192]\n    stp x26, x27, [x16, #208]\n    stp x28, x29, [x16, #224]\n    str x30, [x16, #240]\n"
    "    mov x9, sp\n    str x9, [x16, #248]\n    sub x9, x9, #0x400\n    ldp x10, x11, [x9]\n    stp x10, x11, [x16, #128]\n"
    "    adrp x9, _g_host@PAGE\n    add x9, x9, _g_host@PAGEOFF\n    ldr x10, [x9, #96]\n    mov sp, x10\n"
    "    ldp x19, x20, [x9]\n    ldp x21, x22, [x9, #16]\n    ldp x23, x24, [x9, #32]\n    ldp x25, x26, [x9, #48]\n"
    "    ldp x27, x28, [x9, #64]\n    ldp x29, x30, [x9, #80]\n    ret\n"
);

static size_t word_of(const uint32_t *label) { return (size_t)(label - vphone_hv_cssc_code); }
static size_t guard_word_of(const uint32_t *label) { return (size_t)(label - vphone_hv_read_guard_code); }
static uint32_t load_literal(uint32_t rt, size_t from, size_t literal) {
    return 0x58000000U | (uint32_t)(((literal - from) & 0x7ffffU) << 5) | rt;
}
static uint32_t branch(size_t from, size_t to) { return 0x14000000U | ((uint32_t)(to - from) & 0x03ffffffU); }

static void prepare(void) {
    size_t n = word_of(vphone_hv_cssc_end), replaced = 0;
    g_code = mmap(NULL, WORDS * 4U, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANON | MAP_JIT, -1, 0);
    assert(g_code != MAP_FAILED && n < GUARD && GUARD + vphone_hv_read_guard_bytes() / 4U < GUARD_ENTRY);
    pthread_jit_write_protect_np(0);
    for (size_t i = 0; i < n; i++) {
        uint32_t w = vphone_hv_cssc_code[i], sub = w;
        switch (w) {
        case 0xd5385200U: sub = load_literal(0, i, ESR_LITERAL); break;       /* mrs x0, esr_el1 */
        case 0xd5384020U: sub = load_literal(0, i, ELR_LITERAL); break;       /* mrs x0, elr_el1 */
        case 0xd5384001U: sub = load_literal(1, i, SPSR_LITERAL); break;      /* mrs x1, spsr_el1 */
        case 0xd5384032U: sub = load_literal(REG_X18, i, ELR_LITERAL); break; /* mrs x18, elr_el1 */
        case 0xd5184033U: sub = 0xf81e83f3U; break;                           /* msr elr_el1, x19: [sp, #-24] */
        case 0xd5384033U: sub = 0xf85e83f3U; break;                           /* mrs x19, elr_el1 */
        case 0xd5184032U: sub = 0xf81e03f2U; break;                           /* msr elr_el1, x18: [sp, #-32] */
        case 0xd5184020U: sub = 0xf81d83e0U; break;                           /* msr elr_el1, x0: [sp, #-40] */
        case 0xd5184001U: sub = 0xf81d03e1U; break;                           /* msr spsr_el1, x1: [sp, #-48] */
        case 0xd5185201U: sub = 0xf81c83e1U; break;                           /* msr esr_el1, x1: [sp, #-56] */
        default: assert((w >> 20) != 0xd51U && (w >> 20) != 0xd53U);          /* no other system register */
        }
        replaced += sub != w;
        g_code[i] = sub;
    }
    assert(replaced == 11);
    for (size_t i = 0; i < vphone_hv_read_guard_bytes() / 4U; i++) {
        uint32_t w = vphone_hv_read_guard_code[i];
        if (w == 0xd5384020U) w = load_literal(0, GUARD + i, ELR_LITERAL); /* mrs x0, elr_el1 */
        else if (w == 0xd5184020U) w = 0xf81d83e0U;                        /* msr elr_el1, x0: [sp, #-40] */
        g_code[GUARD + i] = w;
    }
    const size_t guard_return = GUARD + vphone_hv_read_guard_bytes() / 4U - 1U;
    assert(g_code[guard_return] == 0xd69f03e0U); /* eret */
    const struct { size_t from; uint32_t kind; } ways[] = {
        {word_of(vphone_hv_cssc_to_kernel), TO_KERNEL}, {word_of(vphone_hv_cssc_to_fault_handler), TO_FAULT_HANDLER},
        {word_of(vphone_hv_cssc_to_program), TO_PROGRAM},
        {GUARD + guard_word_of(vphone_hv_read_guard_to_kernel), GUARD_TO_KERNEL}, {guard_return, GUARD_TO_RESUME},
    };
    for (size_t i = 0, at = EXITS; i < sizeof(ways) / sizeof(ways[0]); i++) {
        assert(g_code[ways[i].from] == 0x14000000U || ways[i].kind == GUARD_TO_RESUME);
        g_code[ways[i].from] = branch(ways[i].from, at);
        if (ways[i].kind == TO_PROGRAM) g_code[at++] = 0xa9408400U; /* ldp x0, x1, [x0, #8], as before the return */
        g_code[at++] = 0xd11003ffU;                                 /* sub sp, sp, #0x400 */
        g_code[at++] = 0xa90047f0U;                                 /* stp x16, x17, [sp] */
        g_code[at++] = 0x911003ffU;                                 /* add sp, sp, #0x400 */
        g_code[at] = load_literal(16, at, EXIT_LITERAL); at++;
        g_code[at++] = 0xd2800011U | (ways[i].kind << 5);           /* mov x17, #kind */
        g_code[at++] = 0xd61f0200U;                                 /* br x16 */
    }
    const struct { size_t stub, to; } entries[] = {
        {ENTRY, 0}, {FAULT_ENTRY, word_of(vphone_hv_cssc_fault)}, {GUARD_ENTRY, GUARD},
    };
    for (size_t i = 0; i < 3; i++) {
        g_code[entries[i].stub] = load_literal(16, entries[i].stub, X16_LITERAL);
        g_code[entries[i].stub + 1U] = branch(entries[i].stub + 1U, entries[i].to);
    }
    void (*exit_to)(void) = leave;
    memcpy(g_code + EXIT_LITERAL, &exit_to, 8);
    pthread_jit_write_protect_np(1);
    sys_icache_invalidate(g_code, WORDS * 4U);
}

static void set_literal(size_t word, uint64_t value) {
    if (!memcmp(g_code + word, &value, 8)) return;
    pthread_jit_write_protect_np(0);
    memcpy(g_code + word, &value, 8);
    pthread_jit_write_protect_np(1);
}

static uint64_t stack_word(uint64_t sp, int64_t off) {
    uint64_t v;
    memcpy(&v, (const void *)(sp + (uint64_t)off), 8);
    return v;
}

/* Runs the code behind an entry stub from the registers in `in`; the answer is the way out. */
static uint64_t run(const cpu_t *in, size_t entry, uint64_t esr, uint64_t elr, uint64_t spsr) {
    set_literal(ESR_LITERAL, esr);
    set_literal(ELR_LITERAL, elr);
    set_literal(SPSR_LITERAL, spsr);
    set_literal(X16_LITERAL, in->x[16]);
    g_cpu = *in;
    g_cpu.pc = (uint64_t)(g_code + entry);
    enter();
    return g_cpu.pc;
}

// MARK: - The Architecture's Description

static int64_t signed_of(uint64_t v, bool wide) { return wide ? (int64_t)v : (int64_t)(int32_t)(uint32_t)v; }

static bool describe(uint32_t w, const uint64_t x[31], uint64_t *result) {
    const bool wide = w >> 31;
    const uint64_t mask = wide ? UINT64_MAX : UINT32_MAX;
    const uint32_t rn = (w >> 5) & 31U, rm = (w >> 16) & 31U, bits = wide ? 64U : 32U;
    const uint64_t a = (rn == 31U ? 0 : x[rn]) & mask;
    uint64_t b, r = 0;
    uint32_t kind;
    if ((w & 0x7ffffc00U) == 0x5ac01800U) {
        while (r < bits && !((a >> r) & 1U)) r++;
        *result = r;
        return true;
    }
    if ((w & 0x7ffffc00U) == 0x5ac01c00U) {
        for (uint32_t i = 0; i < bits; i++) r += (a >> i) & 1U;
        *result = r;
        return true;
    }
    if ((w & 0x7ffffc00U) == 0x5ac02000U) {
        *result = ((a >> (bits - 1U)) & 1U) ? (0ULL - a) & mask : a;
        return true;
    }
    if ((w & 0x7fe0f000U) == 0x1ac06000U) {
        kind = (w >> 10) & 3U;
        b = (rm == 31U ? 0 : x[rm]) & mask;
    } else if ((w & 0x7ff00000U) == 0x11c00000U) {
        kind = (w >> 18) & 3U;
        b = (w >> 10) & 0xffU;
        if (!(kind & 1U) && (b & 0x80U)) b |= ~0xffULL;
        b &= mask;
    } else return false;
    bool greater = (kind & 1U) ? a > b : signed_of(a, wide) > signed_of(b, wide);
    *result = ((kind & 2U) ? !greater : greater) ? a : b;
    return true;
}

// MARK: - Tests

static uint64_t random_value(void) {
    static const uint64_t edges[] = {0, 1, 2, 0x7f, 0x80, 0xff, 0x100, 0x7fffffffULL, 0x80000000ULL, 0xffffffffULL, 0x100000000ULL,
                                     0x7fffffffffffffffULL, 0x8000000000000000ULL, 0xffffffffffffffffULL, 0xffffffffffffff80ULL};
    uint64_t v = ((uint64_t)arc4random() << 32) | arc4random();
    switch (arc4random_uniform(4)) {
    case 0: return edges[arc4random_uniform(sizeof(edges) / sizeof(edges[0]))];
    case 1: return v >> arc4random_uniform(64);
    case 2: return v << arc4random_uniform(64);
    default: return v;
    }
}

static cpu_t random_cpu(void) {
    cpu_t c = {0};
    for (int i = 0; i < 31; i++) c.x[i] = random_value();
    c.sp = (uint64_t)(g_stack + STACK - 0x100);
    return c;
}

/* The registers a way out must leave alone. x18 belongs to macOS here, so its content is not compared. */
static void same_registers(const cpu_t *in, uint32_t first, uint32_t except) {
    for (uint32_t i = first; i < 31U; i++)
        if (i != except && i != REG_X18 && g_cpu.x[i] != in->x[i]) {
            fprintf(stderr, "x%u changed from 0x%llx to 0x%llx\n", i, (unsigned long long)in->x[i], (unsigned long long)g_cpu.x[i]);
            abort();
        }
}

static void check_kernel_entry(const cpu_t *in) {
    assert(g_cpu.sp == in->sp - 16U && stack_word(g_cpu.sp, 0) == in->x[0] && stack_word(g_cpu.sp, 8) == in->x[1]);
    same_registers(in, 2, 31);
}

static bool check_word(uint32_t word) {
    static uint32_t s_word;
    const uint32_t rd = word & 31U, rn = (word >> 5) & 31U, rm = (word >> 16) & 31U;
    cpu_t in = random_cpu();
    uint64_t want = 0;
    s_word = word;
    uint64_t way = run(&in, ENTRY, k_undefined, (uint64_t)&s_word, 0);
    if (!describe(word, in.x, &want)) {
        assert(way == TO_KERNEL);
        check_kernel_entry(&in);
        return false;
    }
    assert(way == TO_PROGRAM && g_cpu.sp == in.sp);
    assert(stack_word(in.sp - 0x110U, -40) == (uint64_t)&s_word + 4U);
    same_registers(&in, 0, rd);
    if (rd != 31U && rd != REG_X18 && rn != REG_X18 && rm != REG_X18 && g_cpu.x[rd] != want) {
        fprintf(stderr, "%08x: 0x%llx, not 0x%llx\n", word, (unsigned long long)g_cpu.x[rd], (unsigned long long)want);
        abort();
    }
    return true;
}

static void test_instructions(void) {
    static const struct { uint32_t word, fields; } forms[] = {
        {0x5ac01800U, 0x3ffU}, {0x5ac01c00U, 0x3ffU}, {0x5ac02000U, 0x3ffU},
        {0x1ac06000U, 0x1f0fffU}, {0x11c00000U, 0xfffffU},
    };
    size_t done = 0, passed_on = 0;
    for (int round = 0; round < 200000; round++) {
        size_t f = (size_t)round % 5U;
        uint32_t word = forms[f].word | (arc4random() & forms[f].fields) | (arc4random() & 0x80000000U);
        assert(check_word(word));
        done++;
        /* A neighbour: most are other instructions and must reach the kernel. */
        if (check_word(word ^ (1U << arc4random_uniform(32)))) done++; else passed_on++;
        if (check_word(arc4random())) done++; else passed_on++;
    }
    printf("ok: %zu instructions evaluated, %zu passed on to the kernel\n", done, passed_on);
}

static void test_other_exceptions(void) {
    static uint32_t s_count = 0x5ac01c00U;
    cpu_t in = random_cpu();
    const uint64_t others[] = {0x56000080ULL, 0x92000007ULL, 0x82000007ULL, 0ULL, 0x2000001ULL, 0x100002000000ULL};
    for (size_t i = 0; i < sizeof(others) / sizeof(others[0]); i++) {
        assert(run(&in, ENTRY, others[i], (uint64_t)&s_count, 0) == TO_KERNEL);
        check_kernel_entry(&in);
    }
    /* Single-stepped. */
    assert(run(&in, ENTRY, k_undefined, (uint64_t)&s_count, 1ULL << 21) == TO_KERNEL);
    check_kernel_entry(&in);
    puts("ok: system calls, faults and single steps go to the kernel as they came");
}

static void test_page_gone(void) {
    /* The state at the read: x0 and x1 pushed, x0 the program's pc, x1 its status, x18 below the stack pointer. */
    const uint64_t pc = 0x1801234567ULL & ~3ULL, status = 0x60000000ULL, read = (uint64_t)(g_code + word_of(vphone_hv_cssc_read));
    cpu_t in = random_cpu();
    uint64_t x0 = in.x[0], x1 = in.x[1], x18 = 0x1818ULL;
    in.x[0] = pc; in.x[1] = status; in.sp -= 16U;
    memcpy((void *)in.sp, &x0, 8); memcpy((void *)(in.sp + 8U), &x1, 8); memcpy((void *)(in.sp - 8U), &x18, 8);
    /* macOS clears x18 when it interrupts a program, so one good run is enough for it. */
    for (int tries = 0; tries < 100; tries++) {
        assert(run(&in, FAULT_ENTRY, 0x96000007ULL, read, 0) == TO_KERNEL);
        if (g_cpu.x[REG_X18] == x18) break;
    }
    assert(g_cpu.sp == in.sp && stack_word(in.sp, 0) == x0 && stack_word(in.sp, 8) == x1);
    assert(stack_word(in.sp, -40) == pc && stack_word(in.sp, -48) == status && stack_word(in.sp, -56) == k_undefined);
    assert(g_cpu.x[REG_X18] == x18);
    same_registers(&in, 2, 31);

    /* Any other fault keeps every register but x18, which the kernel's handler gives up itself, and the stack. */
    for (int64_t off = -8; off <= 8; off += 4) {
        if (off == 0) continue;
        assert(run(&in, FAULT_ENTRY, 0x96000007ULL, read + (uint64_t)off, 0) == TO_FAULT_HANDLER);
        assert(g_cpu.sp == in.sp && stack_word(in.sp, -32) == read + (uint64_t)off);
        same_registers(&in, 0, 31);
    }
    puts("ok: a page that goes away before the read is left to the kernel");
}

static void test_guarded_read(void) {
    /* Not filled in, `adr` gives its own address: the read is then at that word, and so is the place to go on. */
    const uint64_t read = (uint64_t)(g_code + GUARD + guard_word_of(vphone_hv_read_guard_read));
    const uint64_t resume = (uint64_t)(g_code + GUARD + guard_word_of(vphone_hv_read_guard_resume));
    cpu_t in = random_cpu();
    assert(run(&in, GUARD_ENTRY, 0, read, 0) == GUARD_TO_RESUME);
    assert(g_cpu.sp == in.sp && stack_word(in.sp - 16U, -40) == resume);
    same_registers(&in, 0, 31);
    for (int64_t off = -8; off <= 8; off += 4) {
        if (off == 0) continue;
        assert(run(&in, GUARD_ENTRY, 0, read + (uint64_t)off, 0) == GUARD_TO_KERNEL);
        check_kernel_entry(&in);
        same_registers(&in, 0, 31);
    }
    puts("ok: a fault of the guarded read goes on after it, and every other one goes to the kernel");
}

static void put(uint8_t *text, size_t off, uint32_t w) { memcpy(text + off, &w, 4); }
static uint32_t get(const uint8_t *text, size_t off) { uint32_t w; memcpy(&w, text + off, 4); return w; }

static void put_table(uint8_t *text, size_t table) {
    for (size_t i = 0; i < 0x800U; i += 4) put(text, table + i, 0xd503201fU);
    for (size_t slot = 0; slot < 12; slot++) {
        size_t at = table + slot * 0x80U, handler = table + 0x1000U + slot * 0x40U;
        put(text, at, branch(at / 4U, handler / 4U));
        put(text, handler, slot == 4 ? 0xd5384032U : 0xa9bf07e0U);
    }
}

static void test_install(void) {
    enum { SIZE = 0x20000, TABLE = 0x3000, ERET = 0x6000 };
    const size_t bytes = word_of(vphone_hv_cssc_end) * 4U;
    uint8_t *text = malloc(SIZE), *before = malloc(SIZE);
    assert(text && before);
    memset(text, 0x55, SIZE);
    put_table(text, TABLE);
    memcpy(before, text, SIZE);
    assert(!vphone_hv_cssc_install(text, SIZE, ERET) && !memcmp(text, before, SIZE)); /* no cave */

    memset(text + SIZE - 0x1000U, 0, 0x800U);
    memcpy(before, text, SIZE);
    assert(vphone_hv_cssc_install(text, SIZE, ERET));
    size_t cave = TABLE + 8U * 0x80U + (size_t)((int32_t)(get(text, TABLE + 8U * 0x80U) << 6) >> 6) * 4U;
    assert(cave >= SIZE - 0x1000U && cave + bytes <= SIZE - 0x800U && get(text, cave) == 0xa9bf07e0U);
    const struct { const uint32_t *from; size_t to; } ways[] = {
        {vphone_hv_cssc_to_kernel, TABLE + 0x1000U + 8U * 0x40U + 4U}, {vphone_hv_cssc_to_fault_handler, TABLE + 0x1000U + 4U * 0x40U},
        {vphone_hv_cssc_to_program, ERET},
    };
    for (size_t i = 0; i < 3; i++) {
        size_t from = cave + word_of(ways[i].from) * 4U;
        assert(get(text, from) == branch(from / 4U, ways[i].to / 4U));
        put(text, from, 0x14000000U);
    }
    assert(!memcmp(text + cave, vphone_hv_cssc_code, bytes));
    size_t fault = TABLE + 4U * 0x80U;
    assert(get(text, fault) == branch(fault / 4U, cave / 4U + word_of(vphone_hv_cssc_fault)));
    /* Nothing else changed. */
    memset(text + cave, 0, bytes);
    put(text, fault, get(before, fault));
    put(text, TABLE + 8U * 0x80U, get(before, TABLE + 8U * 0x80U));
    assert(!memcmp(text, before, SIZE));

    put_table(text, 0x8000U);
    memcpy(before, text, SIZE);
    assert(!vphone_hv_cssc_install(text, SIZE, ERET) && !memcmp(text, before, SIZE)); /* two tables */
    memcpy(text + 0x8000U, text, 0x800U);
    put(text, TABLE + 9U * 0x80U + 16U, 0);
    memcpy(before, text, SIZE);
    assert(!vphone_hv_cssc_install(text, SIZE, ERET) && !memcmp(text, before, SIZE)); /* a slot that is in use */
    free(text); free(before);
    puts("ok: the code goes into a cave, and unknown vectors stay as they are");
}

static size_t adr_target(const uint8_t *text, size_t off, uint32_t rt) {
    uint32_t w = get(text, off);
    assert((w & 0x9f00001fU) == (0x10000000U | rt));
    int32_t rel = (int32_t)((((w >> 5) & 0x7ffffU) << 2) | ((w >> 29) & 3U));
    return off + (size_t)((int32_t)((uint32_t)rel << 11) >> 11);
}

static void test_guard_install(void) {
    enum { SIZE = 0x20000, TABLE = 0x3000, AT = 0x10004, READ = 0x18008, RESUME = 0x7004, HANDLER = TABLE + 0x1000 };
    const size_t bytes = vphone_hv_read_guard_bytes();
    uint8_t *text = malloc(SIZE), *before = malloc(SIZE);
    assert(text && before);
    memset(text, 0x55, SIZE);
    memcpy(before, text, SIZE);
    assert(!vphone_hv_read_guard_install(text, SIZE, AT, READ, RESUME) && !memcmp(text, before, SIZE)); /* no table */
    put_table(text, TABLE);
    put(text, HANDLER, 0xd503201fU);
    memcpy(before, text, SIZE);
    assert(!vphone_hv_read_guard_install(text, SIZE, AT, READ, RESUME) && !memcmp(text, before, SIZE)); /* another handler */
    put(text, HANDLER, 0xa9bf07e0U);
    memcpy(before, text, SIZE);
    assert(!vphone_hv_read_guard_install(text, SIZE, SIZE - bytes + 4U, READ, RESUME)); /* no room */
    assert(!vphone_hv_read_guard_install(text, SIZE, AT, READ + 0x200000U, RESUME));    /* out of reach */
    assert(!memcmp(text, before, SIZE));

    assert(vphone_hv_read_guard_install(text, SIZE, AT, READ, RESUME));
    const size_t read = AT + guard_word_of(vphone_hv_read_guard_read) * 4U, resume = AT + guard_word_of(vphone_hv_read_guard_resume) * 4U;
    const size_t to_kernel = AT + guard_word_of(vphone_hv_read_guard_to_kernel) * 4U;
    assert(get(text, TABLE) == branch(TABLE / 4U, AT / 4U) && get(text, to_kernel) == branch(to_kernel / 4U, HANDLER / 4U + 1U));
    assert(adr_target(text, read, 1) == READ && adr_target(text, resume, 0) == RESUME);
    put(text, read, *vphone_hv_read_guard_read);
    put(text, resume, *vphone_hv_read_guard_resume);
    put(text, to_kernel, *vphone_hv_read_guard_to_kernel);
    assert(!memcmp(text + AT, vphone_hv_read_guard_code, bytes));
    /* Nothing else changed. */
    memcpy(text + AT, before + AT, bytes);
    put(text, TABLE, get(before, TABLE));
    assert(!memcmp(text, before, SIZE));

    /* After the code for CSSC, as in a guest. */
    memset(text + SIZE - 0x1000U, 0, 0x800U);
    assert(vphone_hv_cssc_install(text, SIZE, 0x6000U) && vphone_hv_read_guard_install(text, SIZE, AT, READ, RESUME));
    free(text); free(before);
    puts("ok: the guard goes where it is told to, and unknown vectors stay as they are");
}

/* The copy for programs without pointer authentication is the same code with other ways out. */
static void test_nopac(void) {
    enum { TABLE_BYTES = 0x800, SLOT_8 = 8 * 0x80, SLOT_4 = 4 * 0x80, ENTRY_WORDS = 15 };
    const size_t bytes = vphone_hv_cssc_nopac_bytes();
#define BEHIND(label) (TABLE_BYTES + word_of(label) * 4U)
    uint8_t *table = calloc(1, TABLE_BYTES + bytes + 4U), *before = malloc(TABLE_BYTES);
    uint32_t entry[ENTRY_WORDS];
    assert(table && before && !vphone_hv_cssc_has_nopac(table));
    for (size_t i = 0; i < TABLE_BYTES; i += 4) put(table, i, arc4random());
    for (size_t i = 0; i < ENTRY_WORDS; i++) entry[i] = arc4random();
    memcpy(before, table, TABLE_BYTES);
    vphone_hv_cssc_put_nopac(table);
    assert(vphone_hv_cssc_has_nopac(table) && !memcmp(before, table, TABLE_BYTES) && get(table, TABLE_BYTES + bytes) == 0);
    vphone_hv_cssc_arm_nopac(table, entry, ENTRY_WORDS);

    assert(get(table, SLOT_8) == branch(SLOT_8 / 4U, TABLE_BYTES / 4U) && !memcmp(table + SLOT_8 + 4U, entry, sizeof(entry)));
    assert(get(table, SLOT_4) == branch(SLOT_4 / 4U, BEHIND(vphone_hv_cssc_fault) / 4U));
    /* To the kernel: x0 and x1 as they were, then the entry that turns pointer authentication on. */
    size_t at = BEHIND(vphone_hv_cssc_to_kernel), pop = BEHIND(vphone_hv_cssc_nopac_pop);
    assert(get(table, at) == branch(at / 4U, pop / 4U) && get(table, pop) == 0xa8c107e0U); /* ldp x0, x1, [sp], #16 */
    assert(get(table, pop + 4U) == branch(pop / 4U + 1U, SLOT_8 / 4U + 1U));
    put(table, at, 0x14000000U);
    put(table, pop + 4U, 0x14000000U);
    /* Back to the program: the same two registers from the same place, and a return. */
    at = BEHIND(vphone_hv_cssc_to_program);
    size_t back = BEHIND(vphone_hv_cssc_nopac_return);
    assert(get(table, at) == branch(at / 4U, back / 4U) && get(table, back) == 0xa9408400U && get(table, back + 4U) == 0xd69f03e0U);
    put(table, at, 0x14000000U);
    /* A fault that is not the code's own: as the table did it before. */
    at = BEHIND(vphone_hv_cssc_to_fault_handler);
    assert(get(table, at) == 0xd40a0c82U); /* hvc #0x5064 */
    put(table, at, 0x14000000U);
    assert(!memcmp(table + TABLE_BYTES, vphone_hv_cssc_code, bytes));
    /* The rest of the table is as it was. */
    memcpy(table + SLOT_8, before + SLOT_8, 4U + sizeof(entry));
    memcpy(table + SLOT_4, before + SLOT_4, 4U);
    assert(!memcmp(table, before, TABLE_BYTES));
#undef BEHIND
    free(table); free(before);
    puts("ok: a second copy serves programs without pointer authentication");
}

int main(void) {
    prepare();
    test_instructions();
    test_other_exceptions();
    test_page_gone();
    test_guarded_read();
    test_install();
    test_guard_install();
    test_nopac();
    return 0;
}
