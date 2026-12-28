#pragma once

#include <Hypervisor/Hypervisor.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

#define VPHONE_SNAP_MAGIC       0x5650534E50303031ULL /* "VPSNP001" */
#define VPHONE_SNAP_VERSION     12U
/* Version 12 has the same layout as 11. The saved guest memory can hold a stub (FAST_SITE_SPRR1_NATIVE) that needs a VMM which
 * knows it, so an older build must refuse 12. A guest from version 11 has no such stub and runs on as it is. */
#define VPHONE_SNAP_VERSION_MIN 11U

static inline bool vphone_snap_version_ok(uint32_t version) {
    return version >= VPHONE_SNAP_VERSION_MIN && version <= VPHONE_SNAP_VERSION;
}

#define VPHONE_SNAP_SYSREG_COUNT 104U
#define VPHONE_SNAP_ICCREG_COUNT 9U

#define VPHONE_SNAP_HW_DBG45    (1U << 0)
#define VPHONE_SNAP_HW_CSV2_2   (1U << 1)
#define VPHONE_SNAP_HW_SCXTNUM0 (1U << 2)
#define VPHONE_SNAP_HW_AMAIR    (1U << 3)
#define VPHONE_SNAP_HW_AFSR0    (1U << 4)
#define VPHONE_SNAP_HW_MDCCINT  (1U << 5)
#define VPHONE_SNAP_HW_SCXTNUM1 (1U << 6)
#define VPHONE_SNAP_HW_AFSR1    (1U << 7)

static const hv_sys_reg_t k_vphone_snap_sysregs[VPHONE_SNAP_SYSREG_COUNT] = {
    HV_SYS_REG_SP_EL0,
    HV_SYS_REG_SP_EL1,
    HV_SYS_REG_SCTLR_EL1,
    HV_SYS_REG_ACTLR_EL1,
    HV_SYS_REG_CPACR_EL1,
    HV_SYS_REG_CSSELR_EL1,
    HV_SYS_REG_TTBR0_EL1,
    HV_SYS_REG_TTBR1_EL1,
    HV_SYS_REG_TCR_EL1,
    HV_SYS_REG_APIAKEYLO_EL1,
    HV_SYS_REG_APIAKEYHI_EL1,
    HV_SYS_REG_APIBKEYLO_EL1,
    HV_SYS_REG_APIBKEYHI_EL1,
    HV_SYS_REG_APDAKEYLO_EL1,
    HV_SYS_REG_APDAKEYHI_EL1,
    HV_SYS_REG_APDBKEYLO_EL1,
    HV_SYS_REG_APDBKEYHI_EL1,
    HV_SYS_REG_APGAKEYLO_EL1,
    HV_SYS_REG_APGAKEYHI_EL1,
    HV_SYS_REG_SPSR_EL1,
    HV_SYS_REG_ELR_EL1,
    HV_SYS_REG_AFSR0_EL1,
    HV_SYS_REG_AFSR1_EL1,
    HV_SYS_REG_ESR_EL1,
    HV_SYS_REG_FAR_EL1,
    HV_SYS_REG_PAR_EL1,
    HV_SYS_REG_MAIR_EL1,
    HV_SYS_REG_AMAIR_EL1,
    HV_SYS_REG_VBAR_EL1,
    HV_SYS_REG_CONTEXTIDR_EL1,
    HV_SYS_REG_TPIDR_EL0,
    HV_SYS_REG_TPIDRRO_EL0,
    HV_SYS_REG_TPIDR_EL1,
    HV_SYS_REG_CNTKCTL_EL1,
    HV_SYS_REG_CNTV_CVAL_EL0,
    HV_SYS_REG_CNTV_CTL_EL0,
    HV_SYS_REG_CNTP_CVAL_EL0,
    HV_SYS_REG_CNTP_CTL_EL0,
    HV_SYS_REG_MDSCR_EL1,
    HV_SYS_REG_MDCCINT_EL1,
    HV_SYS_REG_DBGBVR0_EL1,  HV_SYS_REG_DBGBCR0_EL1,
    HV_SYS_REG_DBGBVR1_EL1,  HV_SYS_REG_DBGBCR1_EL1,
    HV_SYS_REG_DBGBVR2_EL1,  HV_SYS_REG_DBGBCR2_EL1,
    HV_SYS_REG_DBGBVR3_EL1,  HV_SYS_REG_DBGBCR3_EL1,
    HV_SYS_REG_DBGBVR4_EL1,  HV_SYS_REG_DBGBCR4_EL1,
    HV_SYS_REG_DBGBVR5_EL1,  HV_SYS_REG_DBGBCR5_EL1,
    HV_SYS_REG_DBGBVR6_EL1,  HV_SYS_REG_DBGBCR6_EL1,
    HV_SYS_REG_DBGBVR7_EL1,  HV_SYS_REG_DBGBCR7_EL1,
    HV_SYS_REG_DBGBVR8_EL1,  HV_SYS_REG_DBGBCR8_EL1,
    HV_SYS_REG_DBGBVR9_EL1,  HV_SYS_REG_DBGBCR9_EL1,
    HV_SYS_REG_DBGBVR10_EL1, HV_SYS_REG_DBGBCR10_EL1,
    HV_SYS_REG_DBGBVR11_EL1, HV_SYS_REG_DBGBCR11_EL1,
    HV_SYS_REG_DBGBVR12_EL1, HV_SYS_REG_DBGBCR12_EL1,
    HV_SYS_REG_DBGBVR13_EL1, HV_SYS_REG_DBGBCR13_EL1,
    HV_SYS_REG_DBGBVR14_EL1, HV_SYS_REG_DBGBCR14_EL1,
    HV_SYS_REG_DBGBVR15_EL1, HV_SYS_REG_DBGBCR15_EL1,
    HV_SYS_REG_DBGWVR0_EL1,  HV_SYS_REG_DBGWCR0_EL1,
    HV_SYS_REG_DBGWVR1_EL1,  HV_SYS_REG_DBGWCR1_EL1,
    HV_SYS_REG_DBGWVR2_EL1,  HV_SYS_REG_DBGWCR2_EL1,
    HV_SYS_REG_DBGWVR3_EL1,  HV_SYS_REG_DBGWCR3_EL1,
    HV_SYS_REG_DBGWVR4_EL1,  HV_SYS_REG_DBGWCR4_EL1,
    HV_SYS_REG_DBGWVR5_EL1,  HV_SYS_REG_DBGWCR5_EL1,
    HV_SYS_REG_DBGWVR6_EL1,  HV_SYS_REG_DBGWCR6_EL1,
    HV_SYS_REG_DBGWVR7_EL1,  HV_SYS_REG_DBGWCR7_EL1,
    HV_SYS_REG_DBGWVR8_EL1,  HV_SYS_REG_DBGWCR8_EL1,
    HV_SYS_REG_DBGWVR9_EL1,  HV_SYS_REG_DBGWCR9_EL1,
    HV_SYS_REG_DBGWVR10_EL1, HV_SYS_REG_DBGWCR10_EL1,
    HV_SYS_REG_DBGWVR11_EL1, HV_SYS_REG_DBGWCR11_EL1,
    HV_SYS_REG_DBGWVR12_EL1, HV_SYS_REG_DBGWCR12_EL1,
    HV_SYS_REG_DBGWVR13_EL1, HV_SYS_REG_DBGWCR13_EL1,
    HV_SYS_REG_DBGWVR14_EL1, HV_SYS_REG_DBGWCR14_EL1,
    HV_SYS_REG_DBGWVR15_EL1, HV_SYS_REG_DBGWCR15_EL1,
};

static const hv_gic_icc_reg_t k_vphone_snap_iccregs[VPHONE_SNAP_ICCREG_COUNT] = {
    HV_GIC_ICC_REG_SRE_EL1,
    HV_GIC_ICC_REG_PMR_EL1,
    HV_GIC_ICC_REG_BPR0_EL1,
    HV_GIC_ICC_REG_BPR1_EL1,
    HV_GIC_ICC_REG_AP0R0_EL1,
    HV_GIC_ICC_REG_AP1R0_EL1,
    HV_GIC_ICC_REG_CTLR_EL1,
    HV_GIC_ICC_REG_IGRPEN0_EL1,
    HV_GIC_ICC_REG_IGRPEN1_EL1,
};

typedef struct {
    uint32_t cpu_id;
    uint32_t active;
    uint64_t entry_pa;
    uint64_t ctx_id;
    uint64_t gprs[31];
    uint64_t pc;
    uint64_t cpsr;
    uint64_t fpcr;
    uint64_t fpsr;
    hv_simd_fp_uchar16_t simd[32];
    uint64_t sysregs[VPHONE_SNAP_SYSREG_COUNT];
    uint8_t  sysreg_valid[VPHONE_SNAP_SYSREG_COUNT];
    uint64_t icc_regs[VPHONE_SNAP_ICCREG_COUNT];
    uint8_t  icc_valid[VPHONE_SNAP_ICCREG_COUNT];
    uint64_t scxtnum_el0;
    uint64_t scxtnum_el1;
    uint8_t  scxtnum_el0_valid;
    uint8_t  scxtnum_el1_valid;
    uint64_t saved_cntvct;
    uint8_t  vtimer_masked;
    uint8_t  sme_valid;
    uint8_t  sme_streaming_svcr;
    uint8_t  sme_za_enabled;
    uint8_t  tpidr2_valid;
    uint8_t  sme_zt0_valid;
    uint8_t  _pad_sme[3];
    uint32_t sme_svl;
    uint8_t  sme_z[32][64];
    uint8_t  sme_p[16][8];
    uint8_t  sme_za[4096];
    uint8_t  sme_zt0[64];
    uint8_t  smcr_valid;
    uint8_t  _pad[2];
    uint64_t tpidr2_el0;
    uint64_t smcr_el1;
} vphone_hv_vcpu_arch_snap_t;

/* Both must run on the thread that created the vCPU. */
void vphone_hv_snap_capture_vcpu_arch(hv_vcpu_t v, vphone_hv_vcpu_arch_snap_t *out);
void vphone_hv_snap_restore_vcpu_arch(hv_vcpu_t v, const vphone_hv_vcpu_arch_snap_t *in);

/* Copies the allocated ranges of a snapshot's ram.base into fresh (zeroed) guest DRAM. The file must
 * be exactly `size` bytes long. Returns 0 or an errno value. */
int vphone_hv_snap_read_ram_base(const char *path, uint8_t *ram, uint64_t size);

/* Cross-module snapshot save/load hooks */
struct vphone_pci_bus;
struct vphone_pg_bridge;
struct vphone_sep;
struct vphone_pl011;
struct vphone_pl061;
struct vphone_usb;

int vphone_pci_save_state(const struct vphone_pci_bus *bus, const char *path);
int vphone_pci_load_state(struct vphone_pci_bus *bus, const char *path);
int vphone_pci_validate_state_file(const char *path);
int vphone_pci_flush_blk(struct vphone_pci_bus *bus);
uint64_t vphone_pci_get_blk_size(struct vphone_pci_bus *bus);
int vphone_pci_quiesce_workers(struct vphone_pci_bus *bus);
void vphone_pci_resume_workers(struct vphone_pci_bus *bus);
/* Call after the interrupt controller has its state back and before any vCPU runs. */
void vphone_pci_notify_restored(struct vphone_pci_bus *bus);
void vphone_usb_quiesce(struct vphone_usb *usb);
void vphone_usb_resume(struct vphone_usb *usb);
/* Device config word (non-zero = disabled by the guest); only between quiesce and resume. */
bool vphone_usb_quiesced_disabled(const struct vphone_usb *usb);

int vphone_pg_save_state(struct vphone_pg_bridge *pg, const char *pg_path, const char *iosfc_path);
void vphone_pg_extract_ui_state(struct vphone_pg_bridge *pg, void **out_metal_layer,
                                void **out_mode_cb, bool *out_ui_visible,
                                void **out_frame_cb, void **out_frame_cb_ctx);
void vphone_pg_apply_ui_state(struct vphone_pg_bridge *pg, void *metal_layer,
                              void *mode_cb, bool ui_visible,
                              void *frame_cb, void *frame_cb_ctx);
void *vphone_hv_copy_current_iosurface_host_device(void);
void vphone_hv_pg_rdlock(void);
void vphone_hv_pg_wrlock(void);
void vphone_hv_pg_unlock(void);
struct vphone_pg_bridge *vphone_pg_create_restore(
    uint8_t *ram, uint64_t dram_base, uint64_t dram_size,
    uint32_t width, uint32_t height, uint32_t ppi, uint32_t scale, uint32_t refresh_hz,
    const char *shader_cache_path,
    void (*spi_cb)(uint32_t, bool, void *), void *spi_ctx,
    const char *pg_path, const char *iosfc_path);

int vphone_sep_save_snapshot(struct vphone_sep *sep, const char *snap_dir);
int vphone_sep_begin_load_snapshot(struct vphone_sep *sep, const char *snap_dir);
int vphone_sep_finish_load_snapshot(struct vphone_sep *sep);
int vphone_sep_load_snapshot(struct vphone_sep *sep, const char *snap_dir);
int vphone_sep_validate_snapshot_file(const char *path);

int vphone_pl011_save_state(const struct vphone_pl011 *u, void *buf, size_t *io_len);
int vphone_pl011_load_state(struct vphone_pl011 *u, const void *buf, size_t len);
int vphone_pl061_save_state(const struct vphone_pl061 *g, void *buf, size_t *io_len);
int vphone_pl061_load_state(struct vphone_pl061 *g, const void *buf, size_t len);

int vphone_snap_write_file_0600(const char *path, const void *data, size_t len);
/* The destination must be a fresh, zero-filled mapping (16 KiB host-page aligned for full page-level fault skipping). */
bool vphone_snap_read_fresh_ram(FILE *file, uint8_t *dst, size_t len);
int vphone_snap_clone_file_mode(const char *src, const char *dst, unsigned int mode);
int vphone_snap_clone_or_copy_file(const char *src, const char *dst);
int vphone_snap_is_snapshot_dir(const char *dir);
int vphone_snap_normalize_dir(const char *in, char *out, size_t cap);
int vphone_snap_publish_dir(const char *tmp_dir, const char *snap_dir, bool overwrite);
int vphone_snap_remove_tree(const char *path);
int vphone_snap_fsync_dir(const char *dir_path);
int vphone_hv_snapshot_preflight(const char *snap_dir, char *err_buf, size_t err_cap);

typedef struct {
    char target[1024];
    char tmp[1152];
    char bak[1152];
    bool active;
    bool had_orig;
    bool swapped;
} vphone_snap_tx_item_t;

#define VPHONE_SNAP_TX_MAX_ITEMS 8

typedef struct {
    vphone_snap_tx_item_t items[VPHONE_SNAP_TX_MAX_ITEMS];
    int count;
    int fail_swap_idx; /* -1 normally; >= 0 injects a rename failure for unit tests */
    char journal_path[1152];
} vphone_snap_tx_t;

extern vphone_snap_tx_t vphone_hv_g_snap_tx;

void vphone_snap_tx_init(vphone_snap_tx_t *tx);
int  vphone_snap_tx_stage(vphone_snap_tx_t *tx, const char *src, const char *target);
int  vphone_snap_tx_swap(vphone_snap_tx_t *tx);
void vphone_snap_tx_rollback(vphone_snap_tx_t *tx);
void vphone_snap_tx_commit(vphone_snap_tx_t *tx);
int  vphone_snap_tx_recover_journal(const char *vm_dir);

struct vphone_pci_power;
int vphone_pci_power_save_state(const struct vphone_pci_power *pw, void *buf, size_t *io_len);
int vphone_pci_power_load_state(struct vphone_pci_power *pw, const void *buf, size_t len);
size_t vphone_hv_trap_save_ext(void *buf, size_t cap);
int    vphone_hv_trap_load_ext(const void *buf, size_t len);
size_t vphone_shadow_save_shared_l2(void *buf, size_t cap);
int    vphone_shadow_load_shared_l2(const void *buf, size_t len);
size_t vphone_hv_mmio_save_ext(void *buf, size_t cap);
int    vphone_hv_mmio_load_ext(const void *buf, size_t len);

bool vphone_hv_snapshot_gic_failed(void);
extern _Atomic bool vphone_hv_g_snap_input_blocked;
