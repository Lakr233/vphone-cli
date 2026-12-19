#define _DARWIN_C_SOURCE
#include "vphone_hv_blkio.h"

#include <errno.h>
#include <stdlib.h>
#include <string.h>

enum { OPT_OFF, OPT_U32, OPT_STR, OPT_TIMEOUT };

struct opt { const char *flag; uint8_t kind; size_t off; uint32_t min, max, scale; };

#define FIELD(f) offsetof(vphone_blkio_options_t, f)

static const struct opt k_opts[] = {
    { "--disk-nbd-connections", OPT_U32, FIELD(nbd_connections), 1U, 8U, 1U },
    { "--disk-connect-timeout", OPT_U32, FIELD(connect_timeout_s), 1U, 3600U, 1U },
    { "--disk-reconnect-timeout", OPT_TIMEOUT, FIELD(reconnect_timeout_s), 1U, 1000000U, 1U },
    { "--disk-io-timeout", OPT_U32, FIELD(io_timeout_s), 1U, 3600U, 1U },
    { "--disk-no-write-behind", OPT_OFF, FIELD(no_write_behind), 0U, 0U, 0U },
    { "--disk-barrier-is-flush", OPT_OFF, FIELD(barrier_is_flush), 0U, 0U, 0U },
    { "--disk-write-buffer-mb", OPT_U32, FIELD(write_buffer_kb), 1U, 4096U, 1024U },
    { "--disk-no-memory-cache", OPT_OFF, FIELD(no_memory_cache), 0U, 0U, 0U },
    { "--disk-memory-cache-mb", OPT_U32, FIELD(memory_cache_kb), 1U, 65536U, 1024U },
    { "--disk-cache", OPT_STR, FIELD(cache_path), 0U, 0U, 0U },
    { "--disk-cache-mb", OPT_U32, FIELD(cache_mb), 1U, 64U << 20, 1U },
    { "--disk-epoch", OPT_STR, FIELD(volume_epoch), 0U, 0U, 0U },
    { "--disk-no-read-ahead", OPT_OFF, FIELD(no_read_ahead), 0U, 0U, 0U },
    { "--disk-read-ahead-kb", OPT_U32, FIELD(read_ahead_kb), 64U, 65536U, 1U },
    { "--disk-boot-set", OPT_STR, FIELD(boot_set_path), 0U, 0U, 0U },
    { "--disk-boot-set-seconds", OPT_U32, FIELD(boot_set_seconds), 1U, 3600U, 1U },
    { "--disk-no-boot-prefetch", OPT_OFF, FIELD(no_boot_prefetch), 0U, 0U, 0U },
    { "--disk-trace", OPT_STR, FIELD(trace_path), 0U, 0U, 0U },
    { "--disk-inject-read-us", OPT_U32, FIELD(inject_read_us), 0U, 10000000U, 1U },
    { "--disk-inject-write-us", OPT_U32, FIELD(inject_write_us), 0U, 10000000U, 1U },
};

int vphone_blkio_parse_option(vphone_blkio_options_t *o, const char *flag, const char *value) {
    for (size_t i = 0; i < sizeof(k_opts) / sizeof(k_opts[0]); i++) {
        const struct opt *k = &k_opts[i];
        if (strcmp(flag, k->flag) != 0) continue;
        void *field = (uint8_t *)o + k->off;
        if (k->kind == OPT_OFF) {
            *(bool *)field = true;
            return 1;
        }
        if (!value || !value[0]) return -1;
        if (k->kind == OPT_STR) {
            *(const char **)field = value;
            return 2;
        }
        if (k->kind == OPT_TIMEOUT && strcmp(value, "forever") == 0) {
            *(uint32_t *)field = UINT32_MAX;
            return 2;
        }
        char *end = NULL;
        errno = 0;
        unsigned long long v = strtoull(value, &end, 10);
        if (errno || *end || value[0] == '-' || v < k->min || v > k->max) return -1;
        *(uint32_t *)field = (uint32_t)v * k->scale;
        return 2;
    }
    return 0;
}

const char *vphone_blkio_options_help(void) {
    return
        "  Remote disk (--disk nbd://host[:port]/export[,nbd://host2[:port]/export], nbd+unix:///export?socket=<path>,\n"
        "  or file://<path> for a local image through the same engine):\n"
        "  --disk-cache <path>         Read cache file (default: none)\n"
        "  --disk-cache-mb <MB>        Size cap of the cache file (default: 4096)\n"
        "  --disk-epoch <str>          Volume epoch; the cache survives a restart only if it matches\n"
        "  --disk-memory-cache-mb <MB> Cache in host memory (default: 16)\n"
        "  --disk-no-memory-cache      Without it and --disk-cache, reads go to the server as they are\n"
        "  --disk-write-buffer-mb <MB> Write-behind buffer (default: 64)\n"
        "  --disk-no-write-behind      Complete writes only when the server answered them\n"
        "  --disk-barrier-is-flush     Treat the Apple barrier as a full flush\n"
        "  --disk-read-ahead-kb <KB>   Largest read-ahead window (default: 1024)\n"
        "  --disk-no-read-ahead        Disable sequential read-ahead\n"
        "  --disk-boot-set <path>      Record what a boot reads; prefetch it on the next (needs --disk-cache)\n"
        "  --disk-boot-set-seconds <s> How long a boot is recorded (default: 60)\n"
        "  --disk-no-boot-prefetch     Record only\n"
        "  --disk-nbd-connections <n>  Connections, if the server allows several (default: 1)\n"
        "  --disk-connect-timeout <s>  Time allowed for the first connection (default: 10)\n"
        "  --disk-reconnect-timeout <s|forever>  Outage after which the disk fails (default: 120)\n"
        "  --disk-io-timeout <s>       Silence that counts as a lost connection (default: 30)\n"
        "  Measurement (any --disk):\n"
        "  --disk-trace <path>         Write one record per request\n"
        "  --disk-inject-read-us <us>  Add latency to backend reads\n"
        "  --disk-inject-write-us <us> Add latency to backend writes, trims and flushes\n"
        "  --disk-trace-summary <path> Print a summary of a trace and exit\n";
}
