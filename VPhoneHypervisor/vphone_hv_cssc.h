#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/*
 * Scalar CSSC (ABS, CNT, CTZ, SMAX, SMIN, UMAX, UMIN) at the kernel's own exception vector.
 *
 * A Mac without FEAT_CSSC takes an undefined-instruction exception for each of them, and the iPhone Duo's
 * system libraries are full of them. The kernel's handler can evaluate them, but only after it has saved
 * the whole thread state, read the instruction with copyin and signed the state again. This code sits
 * between the vector and that handler: it evaluates the instruction on the exception stack and returns to
 * the program. Everything else goes on to the kernel, which finds the registers as the vector left them.
 */

/* Puts the code into a zeroed cave of the kernel's text and points vectors 4 and 8 at it.
 * `eret_off` is the offset of a sequence that loads x0 and x1 from x0 + 8 and returns to the program.
 * Returns false, with the text unchanged, if the vectors are not laid out as expected. */
bool vphone_hv_cssc_install(uint8_t *text, size_t size, size_t eret_off);

/* A program without pointer authentication runs on a vector table of the VMM, whose entries turn it on and
 * go to the kernel's table. These put a second copy of the code directly behind that table and point its
 * vectors 4 and 8 there, so that a CSSC instruction changes neither register. `table` has room for the
 * 2 KiB table and vphone_hv_cssc_nopac_bytes() more.
 *
 * vector 8 of the table keeps `entry`, from its second word on, for everything else. */
size_t vphone_hv_cssc_nopac_bytes(void);
void vphone_hv_cssc_put_nopac(uint8_t *table);
bool vphone_hv_cssc_has_nopac(const uint8_t *table);
void vphone_hv_cssc_arm_nopac(uint8_t *table, const uint32_t *entry, size_t words);

/* The code that answers a program's read of S3_6_C15_C1_5 inside the kernel (vphone_hv_boot.c) reads the
 * program's instruction too, later and on the thread's stack, so its fault arrives on vector 0. The kernel
 * knows no way back from there and panics. This puts code at `at` (vphone_hv_read_guard_bytes() of room) and
 * points vector 0 at it: a fault of the instruction at `read_off` goes on at `resume_off`, with every
 * general register as it was, and everything else goes to the kernel. Returns false, with the text
 * unchanged, if the vectors are not laid out as expected. */
size_t vphone_hv_read_guard_bytes(void);
bool vphone_hv_read_guard_install(uint8_t *text, size_t size, size_t at, size_t read_off, size_t resume_off);

/* The code as assembled, with its places to fill in; for the tests. */
extern const uint32_t vphone_hv_read_guard_code[], vphone_hv_read_guard_read[], vphone_hv_read_guard_to_kernel[],
    vphone_hv_read_guard_resume[], vphone_hv_read_guard_end[];
extern const uint32_t vphone_hv_cssc_code[], vphone_hv_cssc_read[], vphone_hv_cssc_fault[], vphone_hv_cssc_to_kernel[],
    vphone_hv_cssc_to_fault_handler[], vphone_hv_cssc_to_program[], vphone_hv_cssc_end[], vphone_hv_cssc_nopac_pop[],
    vphone_hv_cssc_nopac_to_entry[], vphone_hv_cssc_nopac_return[], vphone_hv_cssc_nopac_end[];
