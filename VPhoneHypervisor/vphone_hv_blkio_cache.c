#define _DARWIN_C_SOURCE
#include "vphone_hv_blkio_internal.h"

#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

/*
 * File layout: header page, slot map (one uint32 per slot, chunk index + 1), then the slots.
 *
 * The map on disk is only ever written by a clean close, and the header says CLEAN only between a
 * clean close and the next open. Opening the file makes DIRTY durable before anything else happens,
 * so after any crash, of the process or of the host, the contents are ignored.
 */

#define CACHE_MAGIC      0x3130454843414356ULL /* "VCACHE01" */
#define CACHE_VERSION    1U
#define CACHE_HDR_SIZE   16384U
#define CACHE_EPOCH_MAX  256U
enum { CACHE_DIRTY = 1, CACHE_CLEAN = 2 };

struct cache_hdr {
    uint64_t magic;
    uint32_t version, state, chunk_size, nslots;
    uint64_t disk_size, map_hash;
    char     epoch[CACHE_EPOCH_MAX];
    uint64_t hdr_hash; /* Over everything before it */
};

enum { SLOT_FREE = 0, SLOT_TAKEN, SLOT_MAPPED, SLOT_DETACHED };

struct slot {
    uint32_t chunk;
    uint16_t refs;
    uint8_t  state, touched;
};

struct blkio_cache {
    int          fd;
    uint32_t     nslots, used, hand, nfree;
    uint64_t     nchunks, data_off, disk_size;
    uint32_t    *map;   /* chunk -> slot + 1 */
    struct slot *slots;
    uint32_t    *free_slots;
    bool         warm;
    char         epoch[CACHE_EPOCH_MAX];
};

uint64_t blkio_hash64(const void *data, size_t len, uint64_t seed) {
    const uint8_t *p = data;
    uint64_t h = seed ^ 0xcbf29ce484222325ULL;
    for (size_t i = 0; i < len; i++) h = (h ^ p[i]) * 0x100000001b3ULL;
    return h ^ (h >> 32);
}

static int full_sync(int fd) {
    /* fsync on macOS leaves the data in the drive's cache, where DIRTY could be lost. */
    if (fcntl(fd, F_FULLFSYNC) == 0) return 0;
    return fsync(fd) == 0 ? 0 : errno;
}

static int write_header(blkio_cache_t *c, uint32_t state, uint64_t map_hash) {
    struct cache_hdr h = {
        .magic = CACHE_MAGIC, .version = CACHE_VERSION, .state = state, .chunk_size = BLKIO_CHUNK_SIZE,
        .nslots = c->nslots, .disk_size = c->disk_size, .map_hash = map_hash,
    };
    memcpy(h.epoch, c->epoch, sizeof(h.epoch));
    h.hdr_hash = blkio_hash64(&h, offsetof(struct cache_hdr, hdr_hash), 0);
    int e = blkio_full_pwrite(c->fd, &h, sizeof(h), 0);
    return e ? e : full_sync(c->fd);
}

static bool load_map(blkio_cache_t *c) {
    struct cache_hdr h;
    if (pread(c->fd, &h, sizeof(h), 0) != (ssize_t)sizeof(h)) return false;
    if (h.magic != CACHE_MAGIC || h.version != CACHE_VERSION || h.state != CACHE_CLEAN ||
        h.chunk_size != BLKIO_CHUNK_SIZE || h.nslots != c->nslots || h.disk_size != c->disk_size ||
        h.hdr_hash != blkio_hash64(&h, offsetof(struct cache_hdr, hdr_hash), 0)) {
        return false;
    }
    if (!c->epoch[0] || memcmp(h.epoch, c->epoch, sizeof(h.epoch)) != 0) return false;
    size_t len = (size_t)c->nslots * sizeof(uint32_t);
    uint32_t *m = malloc(len);
    if (!m) return false;
    bool ok = blkio_full_pread(c->fd, m, len, CACHE_HDR_SIZE) == 0 && blkio_hash64(m, len, 0) == h.map_hash;
    for (uint32_t s = 0; ok && s < c->nslots; s++) {
        if (m[s] == 0U) continue;
        uint64_t chunk = (uint64_t)m[s] - 1ULL;
        if (chunk >= c->nchunks || c->map[chunk] != 0U) { ok = false; break; }
        c->map[chunk] = s + 1U;
        c->slots[s] = (struct slot){ .chunk = (uint32_t)chunk, .state = SLOT_MAPPED };
        c->used++;
    }
    free(m);
    if (!ok) {
        memset(c->map, 0, (size_t)c->nchunks * sizeof(*c->map));
        memset(c->slots, 0, (size_t)c->nslots * sizeof(*c->slots));
        c->used = 0U;
    }
    return ok;
}

static void cache_free(blkio_cache_t *c) {
    if (c->fd >= 0) close(c->fd);
    free(c->map);
    free(c->slots);
    free(c->free_slots);
    free(c);
}

blkio_cache_t *blkio_cache_open(const char *path, uint64_t bytes, uint64_t disk_size, const char *epoch,
                                bool *fatal, char *err, size_t err_cap) {
    *fatal = false;
    blkio_cache_t *c = blkio_xcalloc(sizeof(*c));
    c->disk_size = disk_size;
    c->nchunks = (disk_size + BLKIO_CHUNK_SIZE - 1ULL) >> BLKIO_CHUNK_SHIFT;
    uint64_t slots = bytes >> BLKIO_CHUNK_SHIFT;
    if (slots > c->nchunks) slots = c->nchunks;
    if (slots > UINT32_MAX / 2U) slots = UINT32_MAX / 2U;
    c->nslots = (uint32_t)slots;
    if (epoch) {
        if (strlen(epoch) >= sizeof(c->epoch)) {
            snprintf(err, err_cap, "volume epoch is longer than %u bytes", CACHE_EPOCH_MAX - 1U);
            c->fd = -1;
            cache_free(c);
            *fatal = true;
            return NULL;
        }
        memcpy(c->epoch, epoch, strlen(epoch));
    }
    uint64_t map_len = (uint64_t)c->nslots * sizeof(uint32_t);
    c->data_off = (CACHE_HDR_SIZE + map_len + BLKIO_CHUNK_SIZE - 1ULL) & ~(uint64_t)(BLKIO_CHUNK_SIZE - 1U);
    c->fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (c->fd < 0) {
        snprintf(err, err_cap, "%s: %s", path, strerror(errno));
        cache_free(c);
        return NULL;
    }
    if (flock(c->fd, LOCK_EX | LOCK_NB) != 0) {
        /* Two engines on one cache file means two writers on one volume. */
        *fatal = errno == EWOULDBLOCK;
        snprintf(err, err_cap, "%s: %s", path, *fatal ? "in use by another process" : strerror(errno));
        cache_free(c);
        return NULL;
    }
    c->map = calloc((size_t)c->nchunks + 1U, sizeof(*c->map));
    c->slots = calloc((size_t)c->nslots + 1U, sizeof(*c->slots));
    c->free_slots = malloc(((size_t)c->nslots + 1U) * sizeof(*c->free_slots));
    if (!c->map || !c->slots || !c->free_slots || c->nslots == 0U) {
        snprintf(err, err_cap, "%s: cache of %u slots cannot be set up", path, c->nslots);
        cache_free(c);
        return NULL;
    }
    c->warm = load_map(c);
    int e = 0;
    if (!c->warm && ftruncate(c->fd, 0) != 0) e = errno;
    if (!e && ftruncate(c->fd, (off_t)(c->data_off + ((uint64_t)c->nslots << BLKIO_CHUNK_SHIFT))) != 0) e = errno;
    /* Until DIRTY is on the medium nothing may change, in the cache or on the volume. */
    if (!e) e = write_header(c, CACHE_DIRTY, 0);
    if (e) {
        snprintf(err, err_cap, "%s: %s", path, strerror(e));
        cache_free(c);
        return NULL;
    }
    for (uint32_t s = c->nslots; s-- > 0U;) {
        if (c->slots[s].state == SLOT_FREE) c->free_slots[c->nfree++] = s;
    }
    return c;
}

bool blkio_cache_discard(const char *path) {
    struct stat st;
    if (unlink(path) == 0) return true;
    if (lstat(path, &st) != 0) return errno == ENOENT || errno == ENOTDIR;
    return !S_ISREG(st.st_mode); /* Not a cache file, now or later */
}

bool     blkio_cache_is_warm(const blkio_cache_t *c) { return c->warm; }
uint32_t blkio_cache_slots(const blkio_cache_t *c) { return c->nslots; }
uint32_t blkio_cache_used(const blkio_cache_t *c) { return c->used; }

uint32_t blkio_cache_lookup(blkio_cache_t *c, uint64_t chunk, bool touch) {
    uint32_t v = chunk < c->nchunks ? c->map[chunk] : 0U;
    if (v == 0U) return BLKIO_NO_SLOT;
    if (touch) c->slots[v - 1U].touched = 1U;
    return v - 1U;
}

static void slot_release(blkio_cache_t *c, uint32_t s) {
    c->slots[s] = (struct slot){ .state = SLOT_FREE };
    c->free_slots[c->nfree++] = s;
}

uint32_t blkio_cache_take(blkio_cache_t *c, uint64_t *evicted) {
    *evicted = UINT64_MAX;
    uint32_t s = BLKIO_NO_SLOT;
    if (c->nfree > 0U) {
        s = c->free_slots[--c->nfree];
    } else {
        for (uint64_t n = 0; n < 2ULL * c->nslots; n++) {
            struct slot *sl = &c->slots[c->hand];
            uint32_t cur = c->hand;
            c->hand = (c->hand + 1U) % c->nslots;
            if (sl->state != SLOT_MAPPED || sl->refs) continue;
            if (sl->touched) { sl->touched = 0U; continue; }
            *evicted = sl->chunk;
            c->map[sl->chunk] = 0U;
            c->used--;
            s = cur;
            break;
        }
    }
    if (s != BLKIO_NO_SLOT) c->slots[s] = (struct slot){ .state = SLOT_TAKEN, .refs = 1U };
    return s;
}

void blkio_cache_commit(blkio_cache_t *c, uint64_t chunk, uint32_t slot) {
    c->slots[slot].chunk = (uint32_t)chunk;
    c->slots[slot].state = SLOT_MAPPED;
    c->map[chunk] = slot + 1U;
    c->used++;
}

void blkio_cache_ref(blkio_cache_t *c, uint32_t slot) { c->slots[slot].refs++; }

void blkio_cache_unref(blkio_cache_t *c, uint32_t slot) {
    struct slot *s = &c->slots[slot];
    if (--s->refs == 0U && s->state != SLOT_MAPPED) slot_release(c, slot);
}

void blkio_cache_drop(blkio_cache_t *c, uint64_t chunk) {
    uint32_t v = chunk < c->nchunks ? c->map[chunk] : 0U;
    if (v == 0U) return;
    c->map[chunk] = 0U;
    c->used--;
    c->slots[v - 1U].state = SLOT_DETACHED;
    if (c->slots[v - 1U].refs == 0U) slot_release(c, v - 1U);
}

static uint64_t slot_off(const blkio_cache_t *c, uint32_t slot) {
    return c->data_off + ((uint64_t)slot << BLKIO_CHUNK_SHIFT);
}

#ifdef BLKIO_TESTING
void blkio_test_cache_io(void); /* Lets the tests stretch the windows around cache file I/O */
#else
static inline void blkio_test_cache_io(void) {}
#endif

int blkio_cache_read(blkio_cache_t *c, uint32_t slot, uint32_t off, void *buf, uint32_t len) {
    blkio_test_cache_io();
    return blkio_full_pread(c->fd, buf, len, slot_off(c, slot) + off);
}

int blkio_cache_write(blkio_cache_t *c, uint32_t slot, uint32_t off, const void *buf, uint32_t len) {
    blkio_test_cache_io();
    return blkio_full_pwrite(c->fd, buf, len, slot_off(c, slot) + off);
}

void blkio_cache_close(blkio_cache_t *c, bool clean) {
    if (!c) return;
    if (clean && c->epoch[0]) {
        size_t len = (size_t)c->nslots * sizeof(uint32_t);
        uint32_t *m = calloc(1, len);
        int e = m ? 0 : ENOMEM;
        for (uint32_t s = 0; m && s < c->nslots; s++) {
            if (c->slots[s].state == SLOT_MAPPED) m[s] = c->slots[s].chunk + 1U;
        }
        if (!e) e = blkio_full_pwrite(c->fd, m, len, CACHE_HDR_SIZE);
        if (!e) e = full_sync(c->fd); /* Slots and map first; only then may the header say CLEAN. */
        if (!e) e = write_header(c, CACHE_CLEAN, blkio_hash64(m, len, 0));
        if (e) BLKIO_LOG("cache not saved: %s\n", strerror(e));
        free(m);
    }
    cache_free(c);
}

/* ---- Boot set ---- */

#define BOOTSET_MAGIC 0x31305445534f4f42ULL /* "BOOSET01" */
#define BOOTSET_MAX   (1U << 20)

struct bootset_hdr {
    uint64_t magic, disk_size;
    uint32_t chunk_size, count;
    uint64_t hash;
};

uint32_t *blkio_bootset_load(const char *path, uint64_t disk_size, uint32_t *count) {
    *count = 0U;
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return NULL;
    struct bootset_hdr h;
    struct stat st;
    uint32_t *v = NULL;
    uint64_t nchunks = (disk_size + BLKIO_CHUNK_SIZE - 1ULL) >> BLKIO_CHUNK_SHIFT;
    if (pread(fd, &h, sizeof(h), 0) == (ssize_t)sizeof(h) && h.magic == BOOTSET_MAGIC &&
        h.disk_size == disk_size && h.chunk_size == BLKIO_CHUNK_SIZE && h.count > 0U && h.count <= BOOTSET_MAX &&
        fstat(fd, &st) == 0 && (uint64_t)st.st_size == sizeof(h) + (uint64_t)h.count * sizeof(uint32_t)) {
        size_t len = (size_t)h.count * sizeof(uint32_t);
        v = malloc(len);
        bool ok = v && blkio_full_pread(fd, v, len, sizeof(h)) == 0 && blkio_hash64(v, len, 0) == h.hash;
        for (uint32_t i = 0; ok && i < h.count; i++) ok = v[i] < nchunks;
        if (ok) {
            *count = h.count;
        } else {
            free(v);
            v = NULL;
        }
    }
    close(fd);
    return v;
}

int blkio_bootset_save(const char *path, uint64_t disk_size, const uint32_t *chunks, uint32_t count) {
    if (count == 0U) return 0;
    if (count > BOOTSET_MAX) count = BOOTSET_MAX;
    char tmp[1024];
    if (snprintf(tmp, sizeof(tmp), "%s.%d.tmp", path, (int)getpid()) >= (int)sizeof(tmp)) return ENAMETOOLONG;
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) return errno;
    size_t len = (size_t)count * sizeof(uint32_t);
    struct bootset_hdr h = {
        .magic = BOOTSET_MAGIC, .disk_size = disk_size, .chunk_size = BLKIO_CHUNK_SIZE, .count = count,
        .hash = blkio_hash64(chunks, len, 0),
    };
    int e = blkio_full_pwrite(fd, &h, sizeof(h), 0);
    if (!e) e = blkio_full_pwrite(fd, chunks, len, sizeof(h));
    if (close(fd) != 0 && !e) e = errno;
    if (!e && rename(tmp, path) != 0) e = errno;
    if (e) (void)unlink(tmp);
    return e;
}
