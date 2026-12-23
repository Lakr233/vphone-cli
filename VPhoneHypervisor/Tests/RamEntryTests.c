/* Cold-boot guest DRAM as a ledger-tagged memory entry: allocation, the mappings made from it, and
 * the hand-off of the entry to a spawned child, through the functions vphone-hv itself calls. */
#define _DARWIN_C_SOURCE
#include "../vphone_hv_main_internal.h"
#include "../vphone_hv_sep_internal.h"

#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(cond, ...) do { if (!(cond)) { fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); exit(1); } } while (0)

#define RAM_SIZE (64ULL * 16384ULL)
#define PG 16384U
#define BIG_SIZE (128ULL << 20)

static uint64_t footprint(void) {
    struct rusage_info_v4 r;
    CHECK(proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&r) == 0, "proc_pid_rusage");
    return r.ri_phys_footprint;
}

static int child(const char *name) {
    /* Another process that knows the name is refused: the parent answers only the pid it spawned. */
    pid_t other = fork();
    if (other == 0) _exit(vphone_sep_int_map_port(name, RAM_SIZE) ? 1 : 0);
    int st = 0;
    if (other < 0 || waitpid(other, &st, 0) != other || !WIFEXITED(st) || WEXITSTATUS(st) != 0) return 6;
    uint8_t *ram = vphone_sep_int_map_port(name, RAM_SIZE);
    if (!ram) return 2;
    if (memcmp(ram, "parent", 6) != 0) return 3;
    memcpy(ram + PG, "child", 5);
    return vphone_sep_int_map_port(name, RAM_SIZE) ? 5 : 0; /* the name answers once */
}

int main(int argc, char **argv) {
    if (argc == 3 && !strcmp(argv[1], "--child")) return child(argv[2]);

    /* Allocation: guest DRAM is a memory entry. */
    char err[256] = "";
    uint8_t *ram = vphone_hv_alloc_ram(RAM_SIZE, err, sizeof(err));
    CHECK(ram && MACH_PORT_VALID(vphone_hv_g_ram_entry), "guest DRAM is not a memory entry: %s", err);
    memcpy(ram, "parent", 6);

    /* A second mapping is the same memory (the disk path's), at an offset too (a page alias). */
    uint8_t *second = vphone_hv_ram_map(NULL, (size_t)RAM_SIZE, 0);
    CHECK(second != MAP_FAILED && second != ram && !memcmp(second, "parent", 6), "second mapping");
    second[3 * PG] = 0x5a;
    uint8_t *alias = vphone_hv_ram_map(NULL, PG, 3ULL * PG);
    CHECK(alias != MAP_FAILED && ram[3 * PG] == 0x5a && alias[0] == 0x5a, "mapping at an offset");

    /* A page replaced by a private copy (a kernel-cache overlay) comes back as guest DRAM. */
    void *overlay = mmap(ram + 3 * PG, PG, PROT_READ | PROT_WRITE, MAP_FIXED | MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK(overlay == ram + 3 * PG && ram[3 * PG] == 0 && second[3 * PG] == 0x5a, "overlay");
    CHECK(vphone_hv_ram_map(ram + 3 * PG, PG, 3ULL * PG) == ram + 3 * PG && ram[3 * PG] == 0x5a, "fixed mapping over a page");
    ram[3 * PG] = 0x33;
    CHECK(alias[0] == 0x33, "the remapped page is shared again");

    /* Hand-off: the child maps the entry it asks the name for, and the entry stays this task's. */
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    name_t name = "";
    char *cargv[] = {argv[0], "--child", name, NULL};
    pid_t pid = 0;
    int rc = vphone_sep_int_spawn_with_port(&pid, argv[0], NULL, &attr, cargv, vphone_hv_g_ram_entry, name);
    posix_spawnattr_destroy(&attr);
    CHECK(rc == 0 && pid > 0, "spawn: %s", strerror(rc));
    int st = 0;
    CHECK(waitpid(pid, &st, 0) == pid && WIFEXITED(st) && WEXITSTATUS(st) == 0, "child (%s) status %#x", name, st);
    CHECK(!memcmp(ram + PG, "child", 5), "the child's write is not in this task's mapping");
    uint8_t *third = vphone_hv_ram_map(NULL, PG, 0);
    CHECK(third != MAP_FAILED && !memcmp(third, "parent", 6), "the entry no longer maps after the spawn");

    /* A child that exits without asking ends the wait. */
    char *targv[] = {"/usr/bin/true", NULL};
    posix_spawnattr_init(&attr);
    rc = vphone_sep_int_spawn_with_port(&pid, "/usr/bin/true", NULL, &attr, targv, vphone_hv_g_ram_entry, name);
    posix_spawnattr_destroy(&attr);
    CHECK(rc == ECHILD && pid == 0, "a child that never asked: rc %d pid %d", rc, pid);

    /* The same where the system collects children itself: there is no status to wait for. */
    signal(SIGCHLD, SIG_IGN);
    posix_spawnattr_init(&attr);
    rc = vphone_sep_int_spawn_with_port(&pid, "/usr/bin/true", NULL, &attr, targv, vphone_hv_g_ram_entry, name);
    posix_spawnattr_destroy(&attr);
    signal(SIGCHLD, SIG_DFL);
    CHECK(rc == ECHILD && pid == 0, "a child the system collected: rc %d pid %d", rc, pid);

    /* A child that stays and never asks is ended at the limit. */
    char *sargv[] = {"/bin/sleep", "60", NULL};
    const uint32_t limit_ms = vphone_sep_int_ask_limit_ms;
    vphone_sep_int_ask_limit_ms = 500U;
    posix_spawnattr_init(&attr);
    rc = vphone_sep_int_spawn_with_port(&pid, "/bin/sleep", NULL, &attr, sargv, vphone_hv_g_ram_entry, name);
    posix_spawnattr_destroy(&attr);
    vphone_sep_int_ask_limit_ms = limit_ms;
    CHECK(rc == ETIMEDOUT && pid == 0, "a child that stays silent: rc %d pid %d", rc, pid);
    CHECK(waitpid(-1, NULL, WNOHANG) < 0 && errno == ECHILD, "a child was left behind");

    /* Dropping the handle ends new mappings; the ones made stay. */
    vphone_hv_reset_globals();
    CHECK(vphone_hv_g_ram_entry == MACH_PORT_NULL && vphone_hv_ram_map(NULL, PG, 0) == MAP_FAILED, "handle not dropped");
    CHECK(!memcmp(second, "parent", 6), "existing mapping lost");

    /* The reason for the entry: pages used through two mappings are in phys_footprint once. */
    const uint64_t before = footprint();
    uint8_t *big = vphone_hv_alloc_ram(BIG_SIZE, err, sizeof(err));
    uint8_t *again = big ? vphone_hv_ram_map(NULL, (size_t)BIG_SIZE, 0) : MAP_FAILED;
    CHECK(big && again != MAP_FAILED, "128 MB of guest DRAM: %s", err);
    uint64_t sum = 0;
    for (uint64_t off = 0; off < BIG_SIZE; off += PG) big[off] = 1;
    for (uint64_t off = 0; off < BIG_SIZE; off += PG) sum += again[off];
    const uint64_t used = footprint() - before;
    CHECK(sum == BIG_SIZE / PG && used > BIG_SIZE * 3 / 4 && used < BIG_SIZE * 3 / 2,
          "%llu MB in two mappings count as %llu MB", BIG_SIZE >> 20, used >> 20);
    (void)munmap(big, (size_t)BIG_SIZE);
    (void)munmap(again, (size_t)BIG_SIZE);
    vphone_hv_reset_globals();

    /* A snapshot load reads ram.base into an entry too, and fails without one of the right size. */
    char dir[] = "/tmp/vphone-ram-entry.XXXXXX", base[64];
    CHECK(mkdtemp(dir) != NULL, "mkdtemp");
    snprintf(base, sizeof(base), "%s/ram.base", dir);
    int bfd = open(base, O_CREAT | O_RDWR, 0600);
    CHECK(bfd >= 0 && ftruncate(bfd, (off_t)RAM_SIZE) == 0 && pwrite(bfd, "saved", 5, 5 * PG) == 5, "ram.base");
    vphone_hv_g_snapshot_load_dir = dir;
    uint8_t *loaded = vphone_hv_alloc_ram(RAM_SIZE, err, sizeof(err));
    CHECK(loaded && MACH_PORT_VALID(vphone_hv_g_ram_entry) && !memcmp(loaded + 5 * PG, "saved", 5) && loaded[0] == 0, "snapshot DRAM not read into the entry");
    vphone_hv_reset_globals();
    CHECK(ftruncate(bfd, (off_t)RAM_SIZE / 2) == 0, "shrink ram.base");
    vphone_hv_g_snapshot_load_dir = dir;
    CHECK(!vphone_hv_alloc_ram(RAM_SIZE, err, sizeof(err)) && vphone_hv_g_ram_entry == MACH_PORT_NULL, "a short ram.base was accepted");
    CHECK(strstr(err, dir), "no reason given: %s", err);
    vphone_hv_reset_globals();
    close(bfd);
    unlink(base);
    rmdir(dir);
    printf("RamEntryTests: ok\n");
    return 0;
}
