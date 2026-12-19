#pragma once

#include <Hypervisor/Hypervisor.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define VPHONE_SNAP_MAGIC       0x5650534E50303031ULL /* "VPSNP001" */
#define VPHONE_SNAP_VERSION     4U

#define VPHONE_SNAP_SYSREG_COUNT 56U
#define VPHONE_SNAP_ICCREG_COUNT 9U

static const hv_sys_reg_t k_vphone_snap_sysregs[VPHONE_SNAP_SYSREG_COUNT] = {
    HV_SYS_REG_SP_EL0,
    HV_SYS_REG_SP_EL1,
    HV_SYS_REG_SCTLR_EL1,
    HV_SYS_REG_CPACR_EL1,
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
    HV_SYS_REG_CNTV_CTL_EL0,
    HV_SYS_REG_CNTV_CVAL_EL0,
    HV_SYS_REG_MDSCR_EL1,
    HV_SYS_REG_MDCCINT_EL1,
    HV_SYS_REG_DBGBVR0_EL1,
    HV_SYS_REG_DBGBCR0_EL1,
    HV_SYS_REG_DBGBVR1_EL1,
    HV_SYS_REG_DBGBCR1_EL1,
    HV_SYS_REG_DBGBVR2_EL1,
    HV_SYS_REG_DBGBCR2_EL1,
    HV_SYS_REG_DBGBVR3_EL1,
    HV_SYS_REG_DBGBCR3_EL1,
    HV_SYS_REG_DBGBVR4_EL1,
    HV_SYS_REG_DBGBCR4_EL1,
    HV_SYS_REG_DBGBVR5_EL1,
    HV_SYS_REG_DBGBCR5_EL1,
    HV_SYS_REG_DBGWVR0_EL1,
    HV_SYS_REG_DBGWCR0_EL1,
    HV_SYS_REG_DBGWVR1_EL1,
    HV_SYS_REG_DBGWCR1_EL1,
    HV_SYS_REG_DBGWVR2_EL1,
    HV_SYS_REG_DBGWCR2_EL1,
    HV_SYS_REG_DBGWVR3_EL1,
    HV_SYS_REG_DBGWCR3_EL1,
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
    uint8_t  _pad[7];
} vphone_hv_vcpu_arch_snap_t;

/* Cross-module snapshot save/load hooks */
struct vphone_pci_bus;
struct vphone_pg_bridge;
struct vphone_sep;
struct vphone_pl011;
struct vphone_pl061;
struct vphone_usb;

int vphone_pci_save_state(const struct vphone_pci_bus *bus, const char *path);
int vphone_pci_load_state(struct vphone_pci_bus *bus, const char *path);
int vphone_pci_flush_blk(struct vphone_pci_bus *bus);

int vphone_pg_save_state(struct vphone_pg_bridge *pg, const char *pg_path, const char *iosfc_path);
struct vphone_pg_bridge *vphone_pg_create_restore(
    uint8_t *ram, uint64_t dram_base, uint64_t dram_size,
    uint32_t width, uint32_t height, uint32_t ppi, uint32_t scale,
    void (*spi_cb)(uint32_t, bool, void *), void *spi_ctx,
    const char *pg_path, const char *iosfc_path);

int vphone_sep_save_snapshot(struct vphone_sep *sep, const char *snap_dir);
int vphone_sep_load_snapshot(struct vphone_sep *sep, const char *snap_dir);

int vphone_pl011_save_state(const struct vphone_pl011 *u, void *buf, size_t *io_len);
int vphone_pl011_load_state(struct vphone_pl011 *u, const void *buf, size_t len);
int vphone_pl061_save_state(const struct vphone_pl061 *g, void *buf, size_t *io_len);
int vphone_pl061_load_state(struct vphone_pl061 *g, const void *buf, size_t len);

int vphone_snap_clone_or_copy_file(const char *src, const char *dst);
int vphone_snap_remove_tree(const char *path);
int vphone_snap_fsync_dir(const char *dir_path);
