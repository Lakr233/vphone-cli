/*
 * Host proof harness for the scan that finds the clock check of
 * cameracaptured's session graph (VCamCaptured/Graph/VCamGraphScan.c).
 *
 * The instruction streams are synthetic and laid out like CMCapture's on
 * iOS 27.3.1: the check, and other functions that return the same error.
 * With arguments, each file is an image's __text (two 64-bit words, its
 * address and count, then the code) and the scan prints what it finds.
 *
 * Build/run:  make -C VPhoneGuestComponents test-vcam-graph
 */

#include "VCamGraphScan.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int g_checks = 0;
static int g_fails = 0;

#define CHECK(cond, ...)                          \
  do {                                            \
    g_checks++;                                   \
    if (!(cond)) {                                \
      g_fails++;                                  \
      printf("FAIL %s:%d: ", __FILE__, __LINE__); \
      printf(__VA_ARGS__);                        \
      printf("\n");                               \
    }                                             \
  } while (0)

// MARK: - layout

#define BASE ((uintptr_t)0x1b0dcb000u)
#define WORDS 512u
#define AT(index) (BASE + (uintptr_t)(index) * 4)

static const uint32_t kNop = 0xD503201Fu;
static const uint32_t kPacibsp = 0xD503237Fu;
static const uint32_t kPacibsppc = 0xDAC1A7FEu;
static const uint32_t kRet = 0xD65F03C0u;
static const uint32_t kRetab = 0xD65F0FFFu;
static const uint32_t kCmpX0Zero = 0xF100001Fu;
static const uint32_t kCsetW0Ne = 0x1A9F07E0u;
static const uint32_t kMovW8BadParameter = 0x12863DC8u;   // as in 27.3.1
static const uint32_t kMovW20BadParameter = 0x12863DD4u;  // as in 27.3.1

static uint32_t enc_bl(uintptr_t pc, uintptr_t target) {
  return 0x94000000u | ((uint32_t)((int64_t)(target - pc) / 4) & 0x03FFFFFFu);
}
static uint32_t enc_orr(unsigned rd, unsigned rn, unsigned rm) {
  return 0x2A000000u | (rm << 16) | (rn << 5) | rd;
}
static uint32_t enc_tbz0(unsigned rt, int words) {
  return 0x36000000u | (((uint32_t)words & 0x3FFFu) << 5) | rt;
}

enum {
  kGraph = 8,
  kCall = 40,       // bl requiresMasterClock; orr w21, w21, w0
  kBranch = 51,     // tbz w21, #0, build; mov w8, #-12783
  kBuild = 60,
  kGraphEnd = 100,
  kMethod = 200,    // requiresMasterClock
  kOther = 240,     // a method that returns something else
  kServer = 300,    // another function with the same error
};

static uint32_t g_text[WORDS];

static void build_method(unsigned at, uint32_t entry, uint32_t end) {
  g_text[at] = 0xB4000160u;  // cbz x0, return
  g_text[at + 1] = entry;
  g_text[at + 4] = enc_bl(AT(at + 4), BASE + 0x8000000u);
  g_text[at + 5] = kCmpX0Zero;
  g_text[at + 6] = kCsetW0Ne;
  g_text[at + 9] = end;
  g_text[at + 10] = kRet;
}

static void build_text(void) {
  for (unsigned i = 0; i < WORDS; i++) g_text[i] = kNop;
  g_text[kGraph] = kPacibsp;
  g_text[kCall] = enc_bl(AT(kCall), AT(kMethod));
  g_text[kCall + 1] = enc_orr(21, 21, 0);
  g_text[kBranch] = enc_tbz0(21, kBuild - kBranch);
  g_text[kBranch + 1] = kMovW8BadParameter;
  g_text[kGraphEnd] = kRetab;
  build_method(kMethod, kPacibsp, kNop);
  // The same error elsewhere: after a call, after a branch on another bit, and
  // after a branch on a bit no loop collects.
  g_text[kServer] = kPacibsp;
  g_text[kServer + 4] = enc_bl(AT(kServer + 4), AT(kOther));
  g_text[kServer + 5] = kMovW20BadParameter;
  g_text[kServer + 10] = 0x36080000u | (6u << 5) | 21u;  // tbz w21, #1
  g_text[kServer + 11] = kMovW8BadParameter;
  g_text[kServer + 20] = enc_tbz0(21, 6);
  g_text[kServer + 21] = kMovW8BadParameter;
  g_text[kServer + 30] = kRetab;
}

static int scan(vcc_clock_check_t *check) {
  vcc_graph_text_t text = {g_text, BASE, WORDS};
  return vcc_find_clock_check(&text, check);
}

static void refuses(const char *what, int step) {
  vcc_clock_check_t check;
  int rc = scan(&check);
  CHECK(rc == step, "%s: returned %d, not %d", what, rc, step);
  CHECK(!check.branch && !check.replacement, "%s: a site was given", what);
}

// MARK: - tests

static void test_finds_the_branch(void) {
  static const uint32_t entries[] = {kPacibsp, kPacibsppc, 0xDAC187FEu};
  for (unsigned i = 0; i < 3; i++) {
    build_text();
    build_method(kMethod, entries[i], kNop);
    vcc_clock_check_t check;
    int rc = scan(&check);
    CHECK(rc == 0, "entry %u: returned %d", i, rc);
    CHECK(check.branch == AT(kBranch), "branch 0x%lx", (unsigned long)check.branch);
    CHECK(check.original == g_text[kBranch], "original 0x%08x", check.original);
    CHECK(check.replacement == (0x14000000u | (kBuild - kBranch)), "replacement 0x%08x", check.replacement);
    CHECK(check.requirement == AT(kMethod), "method 0x%lx", (unsigned long)check.requirement);
  }
  // The operands of orr the other way round.
  build_text();
  g_text[kCall + 1] = enc_orr(21, 0, 21);
  vcc_clock_check_t check;
  CHECK(scan(&check) == 0, "orr w21, w0, w21");
}

static void test_encodings_match_the_cache(void) {
  // Words of iOS 27.3.1's CMCapture.
  CHECK(enc_orr(21, 21, 0) == 0x2A0002B5u, "orr w21, w21, w0");
  CHECK(enc_tbz0(21, 10) == 0x36000155u, "tbz w21, #0, +0x28");
}

static void test_refusals(void) {
  build_text();
  g_text[kBranch] = 0x14000000u | (kBuild - kBranch);
  refuses("already taken", -1);

  build_text();
  g_text[kCall + 1] = enc_orr(22, 22, 0);
  refuses("another register collects", -1);

  build_text();
  g_text[kCall] = kNop;
  refuses("nothing is asked", -1);

  build_text();
  g_text[kCall] = enc_bl(AT(kCall), AT(kOther));
  refuses("the method returns something else", -1);

  build_text();
  g_text[kCall] = enc_bl(AT(kCall), BASE + 0x8000000u);
  refuses("the method is outside the image", -1);

  build_text();
  g_text[kMethod + 1] = kNop;
  refuses("the method does not sign", -1);

  build_text();
  g_text[kCall + 4] = kPacibsp;
  refuses("the call is in another function", -1);

  build_text();
  memcpy(&g_text[kServer + 40], &g_text[kCall], (kBuild - kCall) * 4);
  g_text[kServer + 40] = enc_bl(AT(kServer + 40), AT(kMethod));
  refuses("two checks", -2);

  vcc_clock_check_t check;
  vcc_graph_text_t empty = {g_text, BASE, 0};
  CHECK(vcc_find_clock_check(&empty, &check) == -1, "no code");
  // Every length, so that no read passes the end (run with the sanitizer).
  build_text();
  for (size_t count = 0; count <= WORDS; count++) {
    uint32_t *copy = malloc(count * 4 + 1);
    memcpy(copy, g_text, count * 4);
    vcc_graph_text_t part = {copy, BASE, count};
    int rc = vcc_find_clock_check(&part, &check);
    CHECK(rc == (count > kMethod + 10 ? 0 : -1), "%zu words: returned %d", count, rc);
    free(copy);
  }
}

// MARK: - real code

static int print_file(const char *path) {
  uint64_t head[2];
  FILE *file = fopen(path, "rb");
  if (!file || fread(head, sizeof(head), 1, file) != 1) return printf("%s: not readable\n", path), 1;
  uint32_t *words = malloc(head[1] * 4);
  size_t count = words ? fread(words, 4, head[1], file) : 0;
  fclose(file);
  vcc_graph_text_t text = {words, (uintptr_t)head[0], count};
  vcc_clock_check_t check;
  int rc = vcc_find_clock_check(&text, &check);
  printf("%s: %zu words, returned %d, branch 0x%lx 0x%08x -> 0x%08x, method 0x%lx\n", path, count, rc,
         (unsigned long)check.branch, check.original, check.replacement, (unsigned long)check.requirement);
  free(words);
  return rc != 0;
}

int main(int argc, char **argv) {
  if (argc > 1) {
    int failed = 0;
    for (int i = 1; i < argc; i++) failed |= print_file(argv[i]);
    return failed;
  }
  test_encodings_match_the_cache();
  test_finds_the_branch();
  test_refusals();
  printf("vcam graph scan: %d checks, %d failed\n", g_checks, g_fails);
  return g_fails != 0;
}
