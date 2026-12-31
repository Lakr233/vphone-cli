#pragma once

#include <CoreGraphics/CGImage.h>
#include <IOSurface/IOSurfaceRef.h>
#include <Hypervisor/Hypervisor.h>
#include <pthread.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "vphone_hv_blkio_options.h"

/* Core physical memory constants (vphone600ap / vresearch101ap) */
#define VPHONE_DRAM_BASE        0x80000000ULL
#define VPHONE_PAGE_SZ          0x4000ULL
#define VPHONE_ALIGN16K(x)      (((x) + 0x3fffULL) & ~0x3fffULL)
#define VPHONE_ALIGN4(x)        (((x) + 3ULL) & ~3ULL)
#define VPHONE_MAX_AP_CPUS      8U

/* vmapple1 / vresearch1 MMIO & boot memory map */
#define VPHONE_ROM_BASE         0x00100000ULL
#define VPHONE_ROM_SIZE         0x00080000ULL
#define VPHONE_GICD_BASE        0x10000000ULL
#define VPHONE_GICR_BASE        0x10010000ULL
#define VPHONE_GICM_BASE        0x1fff0000ULL
#define VPHONE_GICM_SPI_BASE    64U
#define VPHONE_GICM_SPI_COUNT   64U
#define VPHONE_UART0_BASE       0x20010000ULL
#define VPHONE_PL031_BASE       0x20050000ULL
#define VPHONE_PL061_BASE       0x20060000ULL
#define VPHONE_PVPANIC_BASE     0x20070000ULL
#define VPHONE_SIMPLE_BLK_ROOT_BASE 0x30000000ULL
#define VPHONE_SIMPLE_BLK_UTIL_BASE 0x30010000ULL
#define VPHONE_SIMPLE_BLK_SIZE      0x1000ULL
#define VPHONE_GFX_BASE         0x30200000ULL
#define VPHONE_IOSFC_BASE       0x30210000ULL
#define VPHONE_AES_BASE         0x30220000ULL
#define VPHONE_PMGR_AON_SEC_BASE 0x30230000ULL
#define VPHONE_AVP_RTC_BASE     0x30240000ULL
#define VPHONE_SEP_MBOX_BASE    0x30250000ULL
#define VPHONE_AVP_CTRR_BASE    0x30260000ULL
#define VPHONE_PCIE_ECAM_BASE   0x40000000ULL
#define VPHONE_PCIE_ECAM_SIZE   0x10000000ULL
#define VPHONE_PCIE_MMIO_BASE   0x50000000ULL
#define VPHONE_PCIE_MMIO_SIZE   0x20000000ULL
#define VPHONE_SRAM_BASE        0x70000000ULL
#define VPHONE_SRAM_SIZE        0x10000000ULL

/* GIC SPI interrupt numbers from DeviceTree */
#define VPHONE_SPI_UART0        32U
#define VPHONE_SPI_IOSFC        48U
#define VPHONE_SPI_GFX          49U
#define VPHONE_SPI_AES          50U
#define VPHONE_SPI_AVP_RTC      51U
#define VPHONE_SPI_SEP_RX       52U
#define VPHONE_SPI_SEP_TX       53U

typedef void (*vphone_spi_fn)(uint32_t spi_intid, bool level, void *ctx);
typedef void (*vphone_msi_fn)(uint64_t msi_addr, uint32_t msi_data, uint32_t fallback_spi, void *ctx);

/* ---------- Track 1: Modern VirtIO 1.0 PCIe Bus (vphone_hv_pci.c) ---------- */
typedef struct vphone_pci_bus vphone_pci_bus_t;

vphone_pci_bus_t *vphone_pci_create(uint8_t *ram, uint64_t dram_base, uint64_t dram_size,
                                    vphone_msi_fn msi_cb, void *msi_ctx);
void     vphone_pci_destroy(vphone_pci_bus_t *bus);
void     vphone_pci_destroy_ex(vphone_pci_bus_t *bus, bool for_process_exit);
int      vphone_pci_attach_blk(vphone_pci_bus_t *bus, const char *img_path, bool read_only);
int      vphone_pci_attach_blk_ex(
    vphone_pci_bus_t *bus,
    uint8_t slot,
    const char *img_path,
    bool read_only,
    uint8_t apple_role
);
/* img_path may also be a URL served by the asynchronous engine (vphone_hv_blkio.h); opts may be NULL. */
int      vphone_pci_attach_blk_opts(
    vphone_pci_bus_t *bus,
    uint8_t slot,
    const char *img_path,
    bool read_only,
    uint8_t apple_role,
    const vphone_blkio_options_t *opts
);
int      vphone_pci_attach_vsock(vphone_pci_bus_t *bus, uint64_t guest_cid, const char *unix_sock);
int      vphone_pci_attach_net(vphone_pci_bus_t *bus, const uint8_t mac[6]);
bool     vphone_pci_handles_ipa(const vphone_pci_bus_t *bus, uint64_t ipa);
uint64_t vphone_pci_mmio_read(vphone_pci_bus_t *bus, uint64_t ipa, uint32_t sz);
void     vphone_pci_mmio_write(vphone_pci_bus_t *bus, uint64_t ipa, uint32_t sz, uint64_t val);
void     vphone_pci_get_stats(const vphone_pci_bus_t *bus, uint64_t *r_cnt, uint64_t *w_cnt,
                              uint64_t *msi_cnt, uint64_t *fb_cnt);

/* ---------- Track 2A: ParavirtualizedGraphics Bridge (vphone_hv_gpu.m) ---------- */
typedef struct vphone_pg_bridge vphone_pg_bridge_t;

vphone_pg_bridge_t *vphone_pg_create(uint8_t *ram, uint64_t dram_base, uint64_t dram_size,
                                     uint32_t width, uint32_t height,
                                     vphone_spi_fn spi_cb, void *spi_ctx);
vphone_pg_bridge_t *vphone_pg_create_ex(uint8_t *ram, uint64_t dram_base, uint64_t dram_size,
                                        uint32_t width, uint32_t height, uint32_t ppi, uint32_t scale, uint32_t refresh_hz,
                                        const char *shader_cache_path,
                                        vphone_spi_fn spi_cb, void *spi_ctx);
void     vphone_pg_destroy(vphone_pg_bridge_t *pg);
bool     vphone_pg_handles_ipa(uint64_t ipa);
uint64_t vphone_pg_mmio_read(vphone_pg_bridge_t *pg, uint64_t ipa, uint32_t sz);
void     vphone_pg_mmio_write(vphone_pg_bridge_t *pg, uint64_t ipa, uint32_t sz, uint64_t val);
uint64_t vphone_pg_frame_count(const vphone_pg_bridge_t *pg);
uint64_t vphone_pg_first_frame_ticks(const vphone_pg_bridge_t *pg);
int      vphone_pg_save_png(vphone_pg_bridge_t *pg, const char *png_path);
void     vphone_pg_set_metal_layer(vphone_pg_bridge_t *pg, void *ca_metal_layer_or_null);
void     vphone_pg_set_ui_visible(vphone_pg_bridge_t *pg, bool visible);
void     vphone_pg_present_existing_frame(vphone_pg_bridge_t *pg);
CGImageRef vphone_pg_copy_cgimage(vphone_pg_bridge_t *pg);
IOSurfaceRef vphone_pg_copy_iosurface(vphone_pg_bridge_t *pg);
bool vphone_pg_render_iosurface(vphone_pg_bridge_t *pg, IOSurfaceRef dst);
bool vphone_pg_render_slot(vphone_pg_bridge_t *pg, IOSurfaceRef dst, CFTypeRef *slot);
vphone_pg_bridge_t *vphone_pg_retain(vphone_pg_bridge_t *pg);
void vphone_pg_release(vphone_pg_bridge_t *pg);
typedef void (*vphone_pg_frame_cb_t)(uint64_t frame_count, uint32_t width, uint32_t height, void *ctx);
void vphone_pg_set_frame_callback(vphone_pg_bridge_t *pg, vphone_pg_frame_cb_t cb, void *ctx);
void     vphone_pg_get_display_size(const vphone_pg_bridge_t *pg, uint32_t *out_w, uint32_t *out_h);
void     vphone_pg_get_stats(const vphone_pg_bridge_t *pg, uint64_t *gfx_r, uint64_t *gfx_w,
                             uint64_t *iosfc_r, uint64_t *iosfc_w, uint64_t *spi48, uint64_t *spi49);

/* ---------- Track 2B: Unified OpenSEP/SEPOS + Multi-vCPU SMP (vphone_hv_sep.c) ---------- */
typedef struct vphone_sep vphone_sep_t;
typedef struct vphone_smp vphone_smp_t;

vphone_sep_t *vphone_sep_create(uint8_t *ap_ram, uint64_t dram_base, uint64_t dram_size,
                                const char *opensep_path, const char *sepfw_im4p_path,
                                const char *storage_path, vphone_spi_fn spi_cb, void *spi_ctx);
int      vphone_sep_start(vphone_sep_t *sep);
int      vphone_sep_bootstrap_sepos(vphone_sep_t *sep, uint64_t staging_pa);
int      vphone_sep_pause(vphone_sep_t *sep);
int      vphone_sep_resume(vphone_sep_t *sep);
void     vphone_sep_stop(vphone_sep_t *sep);
void     vphone_sep_destroy(vphone_sep_t *sep);
void     vphone_sep_set_ecid(vphone_sep_t *sep, uint64_t ecid);
uint64_t vphone_sep_mmio_read(vphone_sep_t *sep, uint64_t ipa, uint32_t sz);
void     vphone_sep_mmio_write(vphone_sep_t *sep, uint64_t ipa, uint32_t sz, uint64_t val);
bool     vphone_sep_handle_isv0(vphone_sep_t *sep, hv_vcpu_t ap_vcpu, uint64_t ipa, uint32_t insn);
void     vphone_sep_repulse_irq(vphone_sep_t *sep);
int      vphone_sep_save_snapshot(vphone_sep_t *sep, const char *snap_dir);
int      vphone_sep_load_snapshot(vphone_sep_t *sep, const char *snap_dir);
void     vphone_sep_get_stats(const vphone_sep_t *sep, uint64_t *r_cnt, uint64_t *w_cnt,
                              uint64_t *isv0_cnt, uint64_t *msgs, bool *in_tz0, uint64_t *last_pc);

typedef void (*vphone_smp_run_fn)(uint32_t cpu_id, hv_vcpu_t vcpu, hv_vcpu_exit_t *ex,
                                  uint64_t entry_pa, uint64_t ctx_id, void *user_ctx);

vphone_smp_t *vphone_smp_create(uint32_t num_cpus, vphone_smp_run_fn run_fn, void *user_ctx);
void          vphone_smp_destroy(vphone_smp_t *smp);
int           vphone_smp_register_cpu0(vphone_smp_t *smp, hv_vcpu_t vcpu, uint64_t gicr_base);
void          vphone_smp_unregister_cpu0(vphone_smp_t *smp);
uint64_t      vphone_smp_get_gicr(const vphone_smp_t *smp, uint32_t cpu_id);
void          vphone_smp_kick_all(vphone_smp_t *smp);
uint64_t      vphone_smp_handle_psci(vphone_smp_t *smp, uint32_t caller_cpu,
                                     uint64_t fn, uint64_t x1, uint64_t x2, uint64_t x3,
                                     bool *out_shutdown);

/* ---------- Track 3A: Dynamic Firmware, Mach-O, IM4P & DeviceTree (vphone_hv_fw.c) ---------- */
typedef struct {
    uint64_t ro_off, ro_sz;
    uint64_t rx_off, rx_sz;
    uint64_t bx_off, bx_sz;
    uint64_t rs_off, rs_sz;
    uint64_t rw_off, rw_sz;
    uint64_t le_off, le_sz;
    uint64_t virt_base;
    uint64_t entry_va;
} vphone_macho_layout_t;

typedef struct {
    uint64_t el0_ec0_hook_va;
    uint64_t el0_ec0_ret_va;
    uint64_t ml_sign_state_va;
    uint64_t tlbi_stub_va;
    uint64_t serial_putc_off;
    uint64_t sptm_printf_off;
    uint64_t sptm_printf_adrp_val;
} vphone_dyn_hooks_t;

typedef struct vphone_dt_node vphone_dt_node_t;

uint8_t *vphone_fw_load_raw_or_im4p(const char *path, size_t *out_len);
/* Copy the selected kernel IMG4's MANP/love to /chosen/manifest-properties.
 * Raw/IM4P, absent or malformed manifests leave the tree unchanged.
 * May reallocate chosen's children; obtain child pointers after this call. */
bool     vphone_fw_forward_manifest_love(const char *path, vphone_dt_node_t *chosen);
bool     vphone_fw_parse_macho(const uint8_t *raw, size_t len, vphone_macho_layout_t *out);
void     vphone_fw_find_hooks(const uint8_t *kc_rx, size_t kc_rx_sz, uint64_t kc_rx_va,
                              const uint8_t *sptm_rx, size_t sptm_rx_sz, uint64_t sptm_ro_pa,
                              uint64_t dram_base, vphone_dyn_hooks_t *out);
/* Offset of q0 in the state the kernel saves for a trapped program, from the stores in its exception entry; 0 when
 * they are not in `kc_rx` or do not agree. */
uint32_t vphone_fw_find_saved_q0(const uint8_t *kc_rx, size_t kc_rx_sz);

vphone_dt_node_t *vphone_dt_parse(const uint8_t *buf, size_t len);
void              vphone_dt_free(vphone_dt_node_t *root);
vphone_dt_node_t *vphone_dt_find(vphone_dt_node_t *node, const char *name);
void              vphone_dt_set_prop(vphone_dt_node_t *node, const char *name, const void *val, uint32_t len);
uint32_t          vphone_dt_prop_len(const vphone_dt_node_t *node, const char *name);
const uint8_t    *vphone_dt_prop(const vphone_dt_node_t *node, const char *name, uint32_t *len);
void              vphone_dt_set_range(vphone_dt_node_t *node, const char *name, uint64_t a, uint64_t b);
void              vphone_dt_remove_child(vphone_dt_node_t *parent, const char *name);
void              vphone_dt_remove_prop(vphone_dt_node_t *node, const char *name);
void              vphone_dt_trim_cpus(vphone_dt_node_t *root, uint32_t max_cpus);
void              vphone_dt_relocate_gic(vphone_dt_node_t *root, uint64_t gicd_base, uint64_t gicr_base);
void              vphone_dt_resolve_templates(vphone_dt_node_t *node, const uint8_t *sv_buf, size_t sv_len);
void              vphone_dt_sanitize_templates(vphone_dt_node_t *node);
size_t            vphone_dt_serialize(const vphone_dt_node_t *root, uint8_t *out);

/* ---------- Guest NVRAM (vphone_hv_nvram.c) ---------- */
#define VPHONE_NVRAM_BANK_MAX 0x80000U

/* Give the kernel the NVRAM of a normal boot in /chosen: the newest bank in the file
 * at `path`, or a new one. True if the guest can save it, which needs that file as
 * the util disk. */
bool vphone_nvram_prepare_boot(vphone_dt_node_t *root, const char *path);

/* ---------- Track 3B: O(1) Dirty-VA Incremental Shadow TTBR0 (vphone_hv_shadow.c) ---------- */
/* Two 384 MiB banks (24,576 pages/bank), mapped lazily in 16 MiB chunks: a typical 350-400
 * process guest stays inside Bank 0 (~224 MiB resident, zero bank switches), while a long
 * session that overflows Bank 0 into Bank 1 can keep up to 768 MiB resident per VM. */
#define VPHONE_SHADOW_ARENA_SZ  (768ULL * 1024 * 1024)
#define VPHONE_SHADOW_PAGES     (VPHONE_SHADOW_ARENA_SZ / VPHONE_PAGE_SZ)
#define VPHONE_DIRTY_RING_SZ    16U

#define VPHONE_SHADOW_INV_L1     (1U << 0)
#define VPHONE_SHADOW_INV_L2     (1U << 1)
#define VPHONE_SHADOW_INV_L3     (1U << 2)
#define VPHONE_SHADOW_INV_SHARED (1U << 3)

typedef struct vphone_shadow vphone_shadow_t;

vphone_shadow_t *vphone_shadow_create(uint8_t *guest_ram, uint64_t dram_base, uint64_t dram_size,
                                      uint64_t shadow_ipa_base);
void     vphone_shadow_destroy(vphone_shadow_t *sh);
void     vphone_shadow_set_bank_switch_cb(vphone_shadow_t *sh, void (*cb)(void));
void     vphone_shadow_set_change_cb(vphone_shadow_t *sh, void (*cb)(uint64_t va, uint32_t npages));
uint64_t vphone_shadow_sync_full(vphone_shadow_t *sh, uint64_t guest_l1_pa,
                                 uint64_t sprr_el0, uint64_t sprr_el1, bool *out_tlbi);
#ifndef __OBJC__
uint64_t vphone_shadow_sync_full_coherent_atomic(
    vphone_shadow_t *sh, uint64_t guest_l1_pa, uint64_t sprr0, uint64_t sprr1,
    const _Atomic uint_fast64_t *ep_ptr, const _Atomic uint_fast64_t *nf_ptr,
    const _Atomic uint_fast64_t *rd_ptr, const _Atomic uint_fast64_t *rp_ptr,
    const _Atomic uint_fast64_t *sd_ptr, const _Atomic uint_fast64_t *sp_ptr,
    uint64_t *out_ep, uint64_t *out_nf, uint64_t *out_rv, uint64_t *out_sv, bool *out_tlbi);
bool vphone_shadow_resync_root_variants_atomic(
    vphone_shadow_t *sh, uint64_t guest_l1_pa,
    const _Atomic uint_fast64_t *ep_ptr, const _Atomic uint_fast64_t *nf_ptr,
    const _Atomic uint_fast64_t *rd_ptr, const _Atomic uint_fast64_t *rp_ptr,
    const _Atomic uint_fast64_t *sd_ptr, const _Atomic uint_fast64_t *sp_ptr, bool *out_tlbi);
#endif
uint64_t vphone_shadow_sync_full_coherent(vphone_shadow_t *sh, uint64_t guest_l1_pa,
                                          uint64_t sprr_el0, uint64_t sprr_el1,
                                          uint64_t root_ep, uint64_t nf_seq,
                                          uint64_t root_va, uint64_t shared_va, bool *out_tlbi);
uint64_t vphone_shadow_eff_perm_key(uint64_t sprr_el0, uint64_t sprr_el1);
uint64_t vphone_shadow_arena_gen(const vphone_shadow_t *sh);
uint16_t vphone_shadow_root_tag(const vphone_shadow_t *sh, uint64_t shadow_root_pa);
uint64_t vphone_shadow_lookup_pte(const vphone_shadow_t *sh, uint64_t shadow_root_ipa, uint64_t va);
void     vphone_shadow_mark_known_root(uint64_t guest_l1_pa);
bool     vphone_shadow_is_known_root(uint64_t guest_l1_pa);
uint64_t vphone_shadow_get_l2_owner(uint64_t g_l2_pa);
void     vphone_shadow_clear_l2_owner(uint64_t g_l2_pa);
void     vphone_shadow_mark_shared_l2(uint64_t g_l2_pa);
bool     vphone_shadow_is_shared_l2(uint64_t g_l2_pa);
void     vphone_shadow_bump_shared_l2_gen(void);
void     vphone_shadow_bump_l3_dirty_gen(void);
bool     vphone_shadow_resync_root_variants(vphone_shadow_t *sh, uint64_t guest_l1_pa, bool *out_tlbi);
bool     vphone_shadow_sync_va(vphone_shadow_t *sh, uint64_t guest_l1_pa, uint64_t va,
                               uint64_t sprr_el0, uint64_t sprr_el1, bool *out_tlbi);
bool     vphone_shadow_sync_range(vphone_shadow_t *sh, uint64_t guest_l1_pa, uint64_t start_va,
                                  uint32_t npages, uint64_t sprr_el0, uint64_t sprr_el1,
                                  bool *out_tlbi, bool *out_tables);
bool     vphone_shadow_apply_published_range(vphone_shadow_t *sh, uint64_t guest_l1_pa,
                                             uint64_t start_va, uint32_t npages,
                                             uint64_t prev_rv, uint64_t new_rv,
                                             bool *out_tlbi, bool *out_tables, uint64_t *out_agen);
bool     vphone_shadow_apply_shared_range(vphone_shadow_t *sh, uint64_t guest_l1_pa,
                                          uint64_t start_va, uint32_t npages,
                                          uint64_t prev_sv, uint64_t new_sv,
                                          bool *out_tlbi, bool *out_tables, uint64_t *out_agen);
bool     vphone_shadow_copy_code(vphone_shadow_t *sh, uint64_t guest_l1_pa, uint64_t va, uint64_t pa);
bool     vphone_shadow_copy_x1_code(vphone_shadow_t *sh, uint64_t guest_l1_pa, uint64_t va, uint64_t pa,
                                    uint32_t fault_word_idx, bool also_sprr_scxtnum0);
uint32_t vphone_shadow_invalidate_pa(vphone_shadow_t *sh, uint64_t guest_pa, uint64_t *out_owner_l1);
bool     vphone_shadow_invalidate_code_copy_pa(vphone_shadow_t *sh, uint64_t guest_pa);
void     vphone_shadow_reset_globals(void);
void     vphone_shadow_get_stats(const vphone_shadow_t *sh, uint32_t *roots, uint64_t *pages,
                                 uint64_t *full_syncs, uint64_t *va_syncs,
                                 uint64_t *ptes, uint64_t *tlbis, uint32_t *code_copies);
