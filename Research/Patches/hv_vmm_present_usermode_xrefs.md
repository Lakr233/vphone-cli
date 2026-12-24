# `kern.hv_vmm_present` user-mode call sites — iPhone17,3 26.1 (23B85)

Source material: `ipsws/iPhone17,3_26.1_23B85_Restore` (raw IPSW; encrypted DMGs)
and `ipsws/iPhone17,3_26.1_23B85_Restore_extracted` (rebuilt rootfs with split DSC).

This document enumerates every place in user space that reads
`kern.hv_vmm_present` via the `sysctl` family on this firmware, what each
caller appears to do with the result, and what is reasonable to expect from
patching that specific reader instead of the kernel.

## Pages

- [Design and method](hv_vmm_present_usermode_xrefs/design.md)
- [Call sites](hv_vmm_present_usermode_xrefs/inventory.md)
- [Patcher and passthrough](hv_vmm_present_usermode_xrefs/patcher.md)
