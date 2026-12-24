# Firmware Manifest & Component Origins

The erase install firmware is a **hybrid** of three source sets:

1. **PCC vresearch101ap** — boot chain (LLB/iBSS/iBEC/iBoot) and security monitors (SPTM/TXM)
2. **PCC vphone600ap** — runtime components (DeviceTree, SEP, KernelCache, RecoveryMode)
3. **iPhone 17,3** — OS image, trust caches, filesystem

The VM hardware identifies as **vresearch101ap** (BDID 0x90) in DFU mode, so the
BuildManifest identity must use vresearch101ap fields for TSS/SHSH signing. However,
runtime components use the **vphone600** variant because its DeviceTree sets MKB `dt=1`
(allows boot without system keybag), its SEP firmware matches the vphone600 device tree,
and `hardware target` reports as `vphone600ap` for proper iPhone emulation.

`vphone-cli fw prepare` resolves both IPSWs, merges cloudOS firmware into the
iPhone restore directory, then generates the hybrid BuildManifest in Swift.

---

## Pages

- [Sources and components](firmware_manifest_and_origins/components.md)
- [Restore identity and signing](firmware_manifest_and_origins/restore-identity.md)
- [DeviceTree identity rewrites](firmware_manifest_and_origins/device-tree-identity.md)
- [11. Build-version rewrite (EXP-JB-7, opt-in)](firmware_manifest_and_origins/build-version.md)
