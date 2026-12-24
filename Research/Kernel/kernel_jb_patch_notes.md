# Kernel JB Remaining Patches — Research Notes

Last updated: 2026-03-07

> **Historical.** These notes describe `scripts/patchers/kernel_jb.py`, which was
> deleted with the rest of `scripts/patchers/` at commit `d90371a`. The findings
> — what each patch targets, why a matcher overfit, which sites are the
> XNU-backed ones — carried into the Swift port and are why this file is kept;
> the commands are not runnable as written. There is no Python in this
> repository and no environment to install any into. The port lives in
> `Sources/FirmwarePatcher/Kernel/JailbreakPatches/`; to run anything below, recover
> the patchers from git history at `78cbeea`.

## Pages

- [Overview and status](kernel_jb_patch_notes/overview.md)
- [Patch 1: `patch_nvram_verify_permission` — FAILING](kernel_jb_patch_notes/nvram-verify-permission.md)
- [thid_should_crash and cred_label_update_execve](kernel_jb_patch_notes/thid-and-cred-label.md)
