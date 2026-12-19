#include "../LaunchHook/VPhoneX1Lowering.h"
#include <assert.h>
#include <stdint.h>
#include <stdio.h>

static void expect(uint32_t input, uint32_t expected) {
    uint32_t output = 0;
    assert(vp_x1_lower_instruction(input, &output));
    assert(output == expected);
}

static void reject(uint32_t input) {
    uint32_t output = 0xAAAAAAAA;
    assert(!vp_x1_lower_instruction(input, &output));
    assert(output == 0xAAAAAAAA);
}

// MARK: - Paired page lowering

enum { WORDS = 64, PAGE = 16 };

// RETABSPPC, RETAASPPC, AUTIBSPPCi and AUTIASPPCi naming a label `distance`
// words back.
static uint32_t retab(uint32_t distance) { return 0x5520001F | distance << 5; }
static uint32_t retaa(uint32_t distance) { return 0x5500001F | distance << 5; }
static uint32_t autib(uint32_t distance) { return 0xF3A0001F | distance << 5; }
static uint32_t autia(uint32_t distance) { return 0xF380001F | distance << 5; }

// A window of three 16-word pages of NOPs; the middle one is the page.
static void fill(uint32_t *window) {
    for (size_t index = 0; index < WORDS; index++) window[index] = 0xD503201F;
}

static size_t lower(const uint32_t *window, uint32_t *page) {
    for (size_t index = 0; index < PAGE; index++) page[index] = window[PAGE + index];
    return vp_x1_lower_paired_page(window, 3 * PAGE, PAGE, PAGE, page);
}

static void test_paired_page(void) {
    uint32_t window[WORDS];
    uint32_t page[PAGE];

    // A function inside the page: prologue and both kinds of epilogue.
    fill(window);
    window[PAGE + 2] = 0xDAC1A7FE;     // PACIBSPPC
    window[PAGE + 6] = autib(4);       // AUTIBSPPCi before a tail call
    window[PAGE + 9] = retab(7);       // RETABSPPCi
    assert(lower(window, page) == 3);
    assert(page[2] == 0xD503237F && page[6] == 0xD50323FF && page[9] == 0xD65F0FFF);
    assert(page[3] == 0xD503201F);

    // Key A, and the non-branching prologue.
    fill(window);
    window[PAGE + 1] = 0xDAC183FE;     // PACNBIASPPC
    window[PAGE + 5] = retaa(4);
    window[PAGE + 7] = autia(6);
    assert(lower(window, page) == 3);
    assert(page[1] == 0xD503233F && page[5] == 0xD65F0BFF && page[7] == 0xD50323BF);

    // The label must hold a prologue of the same key.
    fill(window);
    window[PAGE + 2] = 0xDAC1A7FE;     // key B
    window[PAGE + 6] = retaa(4);       // key A
    window[PAGE + 8] = retab(5);       // names a NOP
    window[PAGE + 10] = 0x5520615F;    // "_a U" in a string: RETABSPPC-shaped
    assert(lower(window, page) == 0);
    for (size_t index = 0; index < PAGE; index++) assert(page[index] == window[PAGE + index]);

    // A lone prologue is left to its own fault.
    fill(window);
    window[PAGE + 4] = 0xDAC1A7FE;
    assert(lower(window, page) == 0);

    // An epilogue on the next page pairs with a prologue on this one, but only
    // this page is written.
    fill(window);
    window[PAGE + 14] = 0xDAC1A7FE;
    window[2 * PAGE + 3] = retab(5);
    assert(lower(window, page) == 1);
    assert(page[14] == 0xD503237F);

    // A prologue on the previous page pairs with an epilogue on this one.
    fill(window);
    window[PAGE - 2] = 0xDAC1A3FE;     // PACIASPPC
    window[PAGE + 1] = retaa(3);
    assert(lower(window, page) == 1);
    assert(page[1] == 0xD65F0BFF && window[PAGE - 2] == 0xDAC1A3FE);

    // Labels before the window, and a zero distance, name nothing.
    fill(window);
    window[PAGE + 1] = retab(PAGE + 5);
    window[PAGE + 3] = autib(0);
    assert(lower(window, page) == 0);

    // Words the caller already changed are kept, and each word is lowered once.
    fill(window);
    window[PAGE + 2] = 0xDAC1A7FE;
    window[PAGE + 6] = retab(4);
    window[PAGE + 8] = retab(6);
    for (size_t index = 0; index < PAGE; index++) page[index] = window[PAGE + index];
    page[6] = 0xD65F0FFF;
    assert(vp_x1_lower_paired_page(window, 3 * PAGE, PAGE, PAGE, page) == 2);
    assert(page[2] == 0xD503237F && page[6] == 0xD65F0FFF && page[8] == 0xD65F0FFF);

    // A page outside the window, or no buffers, changes nothing.
    assert(vp_x1_lower_paired_page(window, 3 * PAGE, 2 * PAGE + 1, PAGE, page) == 0);
    assert(vp_x1_lower_paired_page(window, 3 * PAGE, 3 * PAGE + 1, 0, page) == 0);
    assert(vp_x1_lower_paired_page(NULL, 3 * PAGE, PAGE, PAGE, page) == 0);
    assert(vp_x1_lower_paired_page(window, 3 * PAGE, PAGE, PAGE, NULL) == 0);
}

int main(void) {
    expect(0xDAC1A7FE, 0xD503237F); // PACIBSPPC -> PACIBSP
    expect(0xDAC187FE, 0xD503237F); // PACNBIBSPPC -> PACIBSP
    expect(0xDAC1A3FE, 0xD503233F); // PACIASPPC -> PACIASP
    expect(0xDAC183FE, 0xD503233F); // PACNBIASPPC -> PACIASP
    expect(0xF3A0009F, 0xD50323FF); // AUTIBSPPCi -> AUTIBSP
    expect(0xF3BFFFFF, 0xD50323FF); // AUTIBSPPCi, maximum distance -> AUTIBSP
    expect(0xDAC1947E, 0xD50323FF); // AUTIBSPPCr -> AUTIBSP
    expect(0xF38000DF, 0xD50323BF); // AUTIASPPCi -> AUTIASP
    expect(0xF39FFFFF, 0xD50323BF); // AUTIASPPCi, maximum distance -> AUTIASP
    expect(0xDAC1909E, 0xD50323BF); // AUTIASPPCr -> AUTIASP
    expect(0x5520011F, 0xD65F0FFF); // RETABSPPCi -> RETAB
    expect(0x5520053F, 0xD65F0FFF); // fsck cold-boot RETABSPPCi -> RETAB
    expect(0x55200B1F, 0xD65F0FFF); // fsck later RETABSPPCi -> RETAB
    expect(0x553FFFFF, 0xD65F0FFF); // RETABSPPCi, maximum distance -> RETAB
    expect(0xD65F0FE5, 0xD65F0FFF); // RETABSPPCr -> RETAB
    expect(0x5500015F, 0xD65F0BFF); // RETAASPPCi -> RETAA
    expect(0x551FFFFF, 0xD65F0BFF); // RETAASPPCi, maximum distance -> RETAA
    expect(0xD65F0BE6, 0xD65F0BFF); // RETAASPPCr -> RETAA
    expect(0xDAC1BBFE, 0xD503219F); // AUTIA171615 -> AUTIA1716
    expect(0xDAC1BFFE, 0xD50321DF); // AUTIB171615 -> AUTIB1716

    expect(0x9A022020, 0x8B020020); // ADDPT x0,x1,x2
    reject(0x9A043FE3);             // SP plus shift 7 has no ordinary equivalent
    expect(0x9A0630BF, 0x8B2670BF); // ADDPT sp,x5,x6,lsl #4
    expect(0xDA092D07, 0xCB090D07); // SUBPT x7,x8,x9,lsl #3
    expect(0xDA0A27FF, 0xCB2A67FF); // SUBPT sp,sp,x10,lsl #1
    expect(0x9B620C20, 0x9B020C20); // MADDPT x0,x1,x2,x3
    expect(0x9B661CA4, 0x9B061CA4); // MADDPT x4,x5,x6,x7
    expect(0x9B6AAD28, 0x9B0AAD28); // MSUBPT x8,x9,x10,x11
    expect(0x9B6EBDAC, 0x9B0EBDAC); // MSUBPT x12,x13,x14,x15

    reject(0xDAC18BFE); // PACIA171615 deliberately unsupported
    reject(0xDAC18FFE); // PACIB171615 deliberately unsupported
    reject(0x00000000); // UDF and every unrelated instruction are forwarded
    reject(0xD503201F); // NOP
    assert(!vp_x1_lower_instruction(0xDAC1A7FE, NULL));
    test_paired_page();
    puts("X1LoweringTests: PASS");
    return 0;
}
