#ifndef VPHONE_HV_MMIO_INTERNAL_H
#define VPHONE_HV_MMIO_INTERNAL_H

#include "vphone_hv_main_internal.h"

#include <pthread.h>

#define VZ_AUX_STORAGE_MAGIC       0x271dad97feb3d5a5ULL
#define VZ_AUX_STORAGE_DATA_OFFSET 0x4000ULL

typedef struct {
    int fd;
    bool read_only;
    bool virtual_zero;
    uint64_t base_offset;
    uint64_t size_bytes;
    uint32_t enable;
    uint32_t status;
    uint32_t qsel;
    uint8_t cfg[64];
    pthread_mutex_t lock;
} vphone_simple_blk_t;

extern vphone_simple_blk_t vphone_hv_g_sblk_root;
extern vphone_simple_blk_t vphone_hv_g_sblk_util;
extern pthread_mutex_t vphone_hv_g_mmio_lock;

void vphone_simple_blk_destroy(vphone_simple_blk_t *b);
void vphone_simple_blk_init(vphone_simple_blk_t *b, const char *path, bool fallback_virtual_32m);
uint64_t vphone_simple_blk_read(vphone_simple_blk_t *b, uint64_t off, uint32_t sz);
void vphone_simple_blk_write(vphone_simple_blk_t *b, uint64_t off, uint64_t val);

uint64_t vphone_avp_rtc_read_locked(uint64_t off);
void vphone_avp_rtc_write_locked(uint64_t off, uint64_t val);
uint64_t vphone_pl031_read_locked(uint64_t off);
void vphone_pl031_write_locked(uint64_t off, uint64_t val);
uint64_t vphone_avp_ctrr_read_locked(uint64_t off);
void vphone_avp_ctrr_write_locked(uint64_t off, uint64_t val);
bool vphone_avp_cfg_byte_writable(uint64_t off);
void vphone_avp_cfg_dma_write_locked(uint64_t req_gpa);
uint64_t vphone_aes_read(uint64_t aes_off);
void vphone_aes_write(uint64_t off, uint64_t val);
uint32_t vphone_sio_aes_disable_read_locked(void);
void vphone_sio_aes_disable_write_locked(uint64_t val);
void vphone_avp_periph_reset(void);
void vphone_sep_ensure_started(const vphone_hv_vmm_ctx_t *vctx);

#endif
