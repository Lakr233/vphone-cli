[Patch comparison](../0_binary_patch_comparison.md)

# The minimal preset

## The `minimal` preset: a restore image instead of patches (2026-10-19)

The patchless variant (`FirmwarePipeline.Variant.less`) was unreachable: every
caller passed `.jb`. It is a preset now, `minimal`, and the variant is
gone. The preset names three sets:

- `com.vphone.patchset.bootchain`, allowing only iBEC's and LLB's patches,
  which the old `.less` variant applied too ("for the serial logs"). AVPBooter,
  iBSS, TXM and the restore ramdisk stay stock, and the pipeline builds no
  patcher for a boot chain component none of whose patches is on. A stock LLB
  does not get the restored guest to its kernel: on 26.6 with cloudOS
  23E5207q it restarts right after its banner, with Apple's ROMs as with
  OpenAVB and OpenSEP (2026-10-19). Which of LLB's patches it needs is open.
  Superseded 2026-11-01/02: none; see "`minimal` boots a stock boot chain" below.
  Reverted 2026-11-03: the stock LLB needs more guest memory than 4096 MB; see
  "`minimal` and `watchos` keep iBEC and LLB again" below.
- `com.vphone.patchset.devicetree`, allowing only the board presentation
  (`devicetree-cfw-serial_number`, `-home_button_type`,
  `-artwork_device_subtype`, `-island_notch_location`) and the haptics and
  microphone-array removals. They change no code.
- `com.vphone.patchset.restore.image` (`FirmwareRestoreImagePatchSet`), new,
  named by no other preset:

| Identifier | What `fw patch` does |
| --- | --- |
| `filesystem-boot-cryptex_merge` | Merges the AppOS and SystemOS cryptexes into the OS image, adds the dyld symlinks, then rebuilds the static trust cache, the mtree and the digest database and root hash (`apfs_sealvolume`) |
| `filesystem-boot-gpu_driver` | Installs the PCC paravirtual GPU driver `fw prepare` staged |
| `filesystem-boot-mobileactivationd_should_hactivate` | The `should_hactivate` patch, in the image |
| `filesystem-boot-vphoned` | vphoned and its launch daemon, in the image |
| `filesystem-boot-iomfb_swapend` | The conversion of `dyld-boot-iomfb_swapend`, in the image: the frame a system submits in the size the restored kernel accepts. Since 2026-12-25, for `minimal` and `watchos`; see [Every swap size, and who decides](kernels.md#every-swap-size-and-who-decides-2026-12-25) |
| `filesystem-exp-launchd_cache_loader_unsecure_cache_gate` (was `filesystem-boot-…`) | NOPs launchd_cache_loader's `launchd_unsecure_cache=` gate. `minimal` and `watchos` no longer select it: `filesystem-boot-vphoned` signs the edited `launchd.plist` instead; see "The stock launchd_cache_loader takes a re-signed launchd.plist" below |
| `filesystem-exp-watch_audio` | Watch images only, via `watchos`: the watchOS-marked virtio sound HAL plugin, a generic-DSP speaker chain, the three VirtualAudio playback routing-gate bypasses, and on watchOS 26.4 the MediaExperience device-class NOP for the virtual-device audio budget. Cannot be toggled without another restore |
| `manifest-boot-digest_rehash` | Rewrites every BuildManifest digest to the files the restore now sends; for an AEA archive, the digest of its decrypted image, which is what Apple's manifests hold and what an 18.x restore checks the written image against |

The kernel and TXM stay stock, and the restore installs a system whose seal
the stock kernel verifies. `CryptexFilesystemPatcher` and `ManifestHashPatcher` used
to emit `filesystem.cryptex.merge` and `manifest.hash`, which no set declared;
they emit the identifiers above, and the pipeline builds each patcher only when
its patch is enabled.

Nothing may write the System volume after the restore, because that breaks the
seal. So for a VM whose plan enables `filesystem-boot-cryptex_merge`:

- `cfw install` touches no disk: it records an empty `Guest` receipt part and
  the install, so the boot gate (`restore-info.json`) passes as for any VM.
  `cfw update-environment` and `cfw update-kernel` refuse.
- `vm create` builds without a template (the offline trim and setup boot write
  the system) and refuses `--template` and the slimming switches, as for an
  Apple TV.
- `fw patch` needs root for the merge (owner-preserving copies on a mounted
  image) and says so. Launchpad runs it through its helper's new
  `patchRestoreImage` verb, which runs `fw patch <vm> --restore-image-only`
  from the receipt-checked store bundle; that flag refuses any selection that
  does not merge the restore image.
- `fw prepare` stages `apfs_sealvolume_<iOS version>` into `<restore>/.tools`
  (the `fw seal-tool` fetch; iOS 18.x.y takes macOS 15.x.y, or without a twin
  the newest macOS 15 below it) and the GPU driver for
  `filesystem-boot-gpu_driver` as for `system-extensions-boot-gpu_bundle`.
  `vm create` and Launchpad now record the preset before `fw prepare`, which
  read `standard` before: the GPU staging followed the wrong selection for any
  other preset as well.

The merged image must not carry the host's `.fseventsd`. `diskutil image
attach` mounts it browsable, so fseventsd starts a log on every writable
mount, and Apple's system volumes have none. With the log in the image, the
mtree listed `.fseventsd`, the restore wrote `.fseventsd/.ramdisk-boot-done`
into the restored volume, and `seal_system_volume` failed ("mtree: cannot
generate the XML dictionary", 26.6 on cloudOS 23E5207q, 2026-10-19). Each
writable mount now deletes the directory before it unmounts, which also stops
fseventsd writing it again for that mount.

The root hash `fw patch` computes has to be the one the restore computes, and
it was not ("Invalid root hash", `apfs_sealvolume` exit 65 in
`seal_system_volume`):

- The remap's `MODIFICATION` was the time of `/private/var` in the mtree,
  on the assumption that `removeSpecificSystemFiles` changes it last. The
  restore's own `mtree -m` sets it from the root entry (`.`), not from the
  newest one: run on 2026-10-19, the device took the root's
  `1792405582.069334279` while `/private/var` said `…582.936736187`. The
  remap takes the root's time now. Corrected 2026-10-23: `mtree -m` takes
  the time of the *first entry in walk order whose time differs* (checked
  with the host's `mtree -m` on a small tree). The restore gets the image as
  it was encrypted, before `removeSpecificSystemFiles`, so that entry is the
  first one edited afterwards. The root was that entry only because the
  browsable mount had created `.fseventsd` and removing it edited the root.
  Since the mounts are `-nobrowse` (6dcc3f2c) there is no `.fseventsd`, the
  root keeps the IPSW's time, and sealing with it failed again ("Invalid
  root hash"; seen on 18.6 22G86 on cloudOS 22G86, where the device took
  `/private/var`'s time). The remap now takes the first mtree entry edited
  since `removeSpecificSystemFiles` started.
- `createDigestAndHash` mounted the image writable only to unmount it again
  for `apfs_sealvolume`, which needs the device; the mount changed the volume
  after the mtree described it. It attaches the image with `-noMount` now.
- The cloudOS restore ramdisk, not the iOS version, decides whether the
  restore runs `mtree -m` at all (2026-11-24). Its `restored_external` reads
  the restore option `SealedVolumeUseFastMtree` (`seal_system_volume`, the
  caller of the routine that logs "Fast mtree path enabled."). When it is
  set, restored skips `mtree -m` and writes `MODIFICATION` from the root
  entry's time, cut to whole seconds. Otherwise `mtree -m` runs as above.
  The option's default is in the binary: `mov w2, #0x0` in cloudOS 26.4
  (23E5207q), `mov w2, #0x1` in cloudOS 27.2 (24B115). The two seal options
  next to it default to `APFSShouldSealSystemVolume()`. Neither ramdisk has
  the `/usr/local/share/restore/options*.plist` that restored reads
  defaults from. The host cannot set the option either: restored copies only
  its allow-list of host restore options, which does not include it, and the
  logged "Restore options:" never show it. The merge chose the fast-path
  time for every iOS 27 image (00e9b5e7, verified on cloudOS 27.2). So
  iPhone17,3 27.2 (24B119) `minimal` on the recommended cloudOS 26.4 sealed
  with the root's `1792721395000000000`. The restore logged "Fast mtree path
  not enabled", its `mtree -m` took the first edited entry
  (`1795503051267718103`), and `apfs_sealvolume` failed with "Invalid root
  hash" (exit 65). The same restore on iOS 26.5, and `standard` 27.2, which
  restores Apple's own image and root hash, were unaffected. The choice
  follows the cloudOS version in the hybrid `BuildManifest.plist` now:
  `usesFastMtree(cloudOSVersion:)`, from 27 on. Setting `ReleaseType
  Internal` only makes ramrod pass `-a` (allow a root-hash mismatch). The
  seal then succeeds, but the volume's hash is not the manifest's, and the
  first boot panics: "APFSX: could not validate root hash Authentication
  error (80)".

  Checked the same day on a fresh `minimal` iPhone17,3 27.2 / cloudOS 26.4
  VM: the restore logged "Fast mtree path not enabled" and "Timestamp set by
  B+I is 1795507764620263876", equal to the host's `Modification time`. The
  seal passed, and the first boot logged "successfully validated on-disk
  root hash". That boot still panics, for a separate and known reason:
  "initproc failed to start … Library not loaded: /usr/lib/libSystem.B.dylib"
  after "syscall to map cache into shared region failed" (`check_np` errno
  12). The iOS 27 cache plus its 512 MiB `maxSlide` does not fit the 26.4
  kernel's 6 GiB shared region (rows JB-20b and 10 below). `standard` fixes
  that with `kernel-boot-shared_region_size` and `dyld-boot-maxslide`, but
  `minimal` selects no kernel patch and its `cfw install` writes nothing. A
  `minimal` iOS 27 guest therefore boots only on a cloudOS 27 kernel (#931).

  Zeroing `maxSlide` in the merge before the seal was tried the same day and
  dropped, because it does not make the pairing boot:

  - iPhone17,3 27.2's merged cache spans `0x18FC94000`. That is more than the
    region's `0x180000000` even at slide 0, so only a wider region helps:
    `kernel-boot-shared_region_size` (`0x1C0000000`, `standard`) or a
    cloudOS 27 kernel.
  - iPad16,1 27.0.1 (24A446) fits at slide 0 (span `0x17D088000`). With
    `maxSlide` zeroed in the merge, the restore sealed, the first boot
    validated the root hash and logged "dyld cache mapped system-wide", and
    launchd ran its early boot tasks. Right after `init-exclavekit` it
    aborted: "initproc exited -- exit reason namespace 2 subcode 0x6"
    (SIGABRT). A `standard` 27.2 guest on the same cloudOS logs "Early boot
    complete" at that point. The panic has row 16's signature: iOS 27's
    libSystem crashes when the 26.4 kernel has no
    `security.mac.lockdown_mode_state_public` sysctl, and `standard` patches
    it with `dyld-boot-lockdown_mode`. The abort message itself was not read
    on this guest.

  So `fw prepare` and `fw patch` refuse a restore image (`minimal`) for an
  iPhone or iPad iOS 27 base on a cloudOS 26 kernel
  (`FirmwareRestoreImagePatchSet.kernelRefusal`). Since 2026-12-25 the two
  kernels decide this instead of the versions: the guest's own kernel has a
  larger shared region than the cloudOS one. The refusal names the
  release's own research board cloudOS and its URL when the catalog has one
  (27.2 → cloudOS 27.2, 24B115), or else `standard`. Launchpad still
  recommends cloudOS 26.4 for iOS 27.2, which `standard` needs, so a
  `minimal` 27.2 machine has to be given cloudOS 27.2 explicitly.

  Checked on main ed3abee9 plus this change, 2026-11-24: a fresh `minimal`
  iPhone17,3 27.2 (24B119) on cloudOS 27.2 (24B115), 4096 MB. The host sealed
  with the root's `1792721395000000000`, the restore logged "Fast mtree path
  enabled" and the same timestamp, and the first boot validated the root
  hash. launchd logged "Early boot complete", and Setup Assistant came up with
  vphoned answering. Developer Mode was armed during Setup Assistant, and a
  restart showed PreBoard's "Ready to Enable Developer Mode". Tapping Enable
  turned it on (`developer_mode.status` enabled). After `setup.skip`, the
  Home Screen was up. A cold stop and start logged "AMFI: Developer Mode Is
  On", with no panic and the Home Screen back. PreBoard draws in a secure
  window: `screen.screenshot` and the host automation screenshot return
  black for it, while the VM window shows it. vphoned's
  `developer_mode.enable` only arms. Called again at PreBoard, it re-arms
  for the next boot and does not confirm.

  With that refusal, the seal fix above changes no catalog pairing on an
  iPhone or iPad: an iOS 27 base meets a cloudOS 27 ramdisk, which takes the
  fast path either way, and an older base meets a 26.x one, which takes
  neither. It matters wherever the two versions disagree: a restore image on
  a guest the refusal does not cover (a watch base of 27 on a cloudOS 26
  ramdisk), any base older than 27 on a cloudOS 27 ramdisk, and the cloudOS
  26 pairing should a future change lift the refusal.

On macOS 26.6.2 two more steps failed (2026-10-23, Mac mini M4):

- `diskutil image attach -mountPoint` refuses a folder that does not exist
  ("Mount point … doesn't exist", exit 64), and the merge attached at a fresh
  `<tmp>/volume` it had not created. Every preset that merges the restore
  image (watchos, minimal) stopped there. The folder is created first now.
- The watchOS 26.4 system image has no partition map: its APFS container
  spans the whole file, and `diskutil image resize` grows it no further than
  that ("Requested size exceeds maximum size"; min 11.05 GB, max = current =
  11.26 GB once merged). Left at that size, `apfs_sealvolume` ran out of space
  remapping the fsroot tree with 541 MB free (ENOSPC, exit 65). `growImage`
  now extends the file and runs `diskutil apfs resizeContainer <container> 0`,
  which gave the same image 2.7 GB free. The iOS images, which diskutil can
  grow, are resized as before.

Corrected 2026-10-24 (macOS 26.5.1, Minimal preset): the iOS OS images have
no partition map either. iPhone17,3 26.5 23F77's `094-54920-099` converts to a
9.31 GB RAW image with 537 MB free, and `diskutil image resize -plist` reports
max = current for it, so `convertToRawImage`'s resize to max left it as it
was. Merging the System OS cryptex (5.2 GB) then ran out of space in the image
("dyld_shared_cache_arm64e.09: No space left on device"), for iOS 18.6 22G86
as well; a 2.12.0 bundle that had built both a day earlier failed the same
way on the same host. `convertToRawImage` keeps the resize to max where it
grows the image and otherwise grows it as `growImage` does, by 16 GiB
(`mergeHeadroom`): the room is sparse, and `shrinkImage` gives it back after
the merge.

The binaries the merge patches (`launchd_cache_loader`, `mobileactivationd`)
are re-signed in Apple's ad-hoc shape (`VPhoneSignOptions.Style.appleAdHoc`),
like the stock binaries around them. The guest's TXM is stock here: it takes
an ad-hoc binary from the static trust cache the merge rebuilds, but rejected
ldid's signature (no ad-hoc flag, empty CMS blob), and launchd panicked at its
first boot task ("launchd_cache_loader - posix_spawn: 85: Bad executable").
vphoned, its launch daemon plist and the rewritten `launchd.plist` belong to
root:wheel, as the system's own; they kept the host user's owner and group.

## `minimal` boots a stock boot chain (2026-11-01, iBEC 2026-11-02)

`minimal` allows no boot chain patch. It still names
`com.vphone.patchset.bootchain`, so `--allow` (`fw set-patches`) can turn one
back on, but with none on the pipeline builds no AVPBooter, iBSS, iBEC or LLB
patcher, and the restore writes Apple's LLB byte for byte (SHA-1 of the
restore tree's `LLB.vresearch101.RELEASE.im4p` equal to the IPSW's). The ten
it named before (`ibec-boot-boot_args`, `ibec-boot-bootx_precondition`,
`ibec-boot-image4_callback`, `ibec-cfw-serial_label`,
`llb-boot-image4_callback`, `llb-boot-boot_args`, `llb-boot-rootfs`,
`llb-boot-panic_bypass`, `llb-cfw-serial_label`, `llb-cfw-display_scale`) are
off. `watchos` allows none either: a Watch7,18 watchOS 26.4 (23T240) guest on
cloudOS 26.4 (23E244), created with `--preset watchos` and the ten blocked,
logged "iBEC: no patches" and "LLB: no patches", was sent the stock iBEC
(380,676 bytes; 746,427 patched), had iBEC and LLB SHA-256-equal to the
cloudOS IPSW's during the restore, and booted to the pairing screen with
vphoned answering `device.info` and `processes.list` (2026-11-02).

LLB is the only iBoot stage of a normal boot: its banner ("Local boot") is
followed directly by the kernel; the `iBoot` image the restore writes to NOR
is not used. With every BuildManifest digest rehashed
(`manifest-boot-digest_rehash`) the TSS ticket covers the images the restore
installs, so the stock LLB's Image4 checks, its APFS sealed-volume checks
(the `0x3B7`/`0x3C2`/`0x110` sites `llb-boot-rootfs` skips; the values are
source line numbers in the APFS mount path that looks up the
`com.apple.os.update-<root hash>` snapshot) and the check `llb-boot-panic_bypass`
skips (`bl; cbnz w0` to a panic at source line 699 on 26.5) all pass.

Checked with Launchpad (`vm create --preset minimal --no-template --block …`),
one VM per row:

| Date | Guest | iBEC | LLB | Result |
| --- | --- | --- | --- | --- |
| 11-01 | iPhone17,3 26.5 23F77, cloudOS 26.5 23F75 | stock | stock | restore finished; boot to SpringBoard (Hello screen) and vphoned |
| 11-01 | iPhone11,6 18.6 22G86, cloudOS 18.6 22G86 | stock | stock | restore failed: the host lost iBEC after it loaded the restore ramdisk, as RestoreDeviceTree was sent ("Unable to find device") |
| 11-01 | iPhone11,6 18.6 22G86, cloudOS 18.6 22G86 | `ibec-boot-image4_callback` only | stock | restore finished; boot to SpringBoard and vphoned |
| 11-02 | iPhone11,6 18.6 22G86, cloudOS 18.6 22G86 | stock | stock | restore finished; boot to SpringBoard and vphoned (bundle 2.12.2-local.4cc10e87) |
| 11-02 | iPhone11,6 18.6 22G86, cloudOS 18.6 22G86 | stock | stock | restore finished; boot to SpringBoard and vphoned |

The failed 18.6 restore was the host's USB connection, not an Image4 check.
iBEC runs only in the DFU restore (it loads the restore SPTM, TXM, trust
cache, ramdisk, device tree, SEP and kernel), and `ibec-boot-image4_callback`
does not relax one property: on 18.6 (iBoot-11881.140.96, the same binary as
iBSS and LLB) its `b.ne` is the stack-canary check in the epilogue of the
property callback (0x91BC) and its `mov x0, x22` the return value, so every
property (AMNM, BNCH, BORD, CEPO, CHIP, CPRO, CSEC, SDOM, ECID, `osev`,
`slvn`, `anrd`, `dpoc`, `hclo`, `nrde`, `pndp`; DGST, EKEY, EPRO, ESEC, DPRO)
passes. In the failed run the stock callback had accepted the ramdisk ("loaded
ramdisk" is printed only after the `rdsk` load returns 0, 0x4ae20), and the
device tree never reached iBEC: no `ea0f64a4253252:981` (a USB request, 0x25050)
follows. The three `337a834f05a86eb:373` after it are iBoot's USB
SET_CONFIGURATION handler (0x23f9c), so iBEC was still running and answered
three re-enumerations by the host, which invalidated idevicerestore's handle.
The stock-iBEC repeats show the same serial log as the patched run: "loaded
device tree" after the ramdisk, then restore mode.

Without `ibec-boot-boot_args`/`llb-boot-boot_args` the kernel gets no
`serial=3 -v`, so the serial log ends at "End of iBoot serial output";
turn the patches back on with `--allow` (`fw set-patches`) for a verbose
kernel log. The serial labels only renamed the iBoot banner, and the display
scale patch is emitted only for a guest that is not 3x, which `minimal` does
not configure (it has no iPad device tree patches).

Why a stock LLB "restarted right after its banner" on 2026-10-19 (26.6 on
cloudOS 23E5207q) was not reproduced: those IPSWs are no longer on this host,
and that day's pipeline still computed a wrong root hash for
the resealed system (both fixed since, see above). Those are the inputs of
the sealed-volume checks `llb-boot-rootfs` skipped, but this is not proven.

Checked again on 2026-11-02 together with the other Minimal changes of that
week (launch-constraint categories in the static trust cache, a signed
`launchd.plist` instead of the `launchd_cache_loader` patch, vphoned's
paravirtual user-client entitlements): int-186 (iPhone11,6 18.6 22G86 on
cloudOS 22G86, `--preset minimal` with no `--allow`/`--block`) applied the
two iBEC image-4 callback instructions (the preset still kept them then),
logged "LLB: no patches" and restored;
its serial log shows the stock LLB's "Local boot" banner on the first boot and
again after a reboot, and SpringBoard and vphoned came up both times.

## `minimal` and `watchos` keep iBEC and LLB again (2026-11-03)

The stock boot chain above was checked only at the default 8192 MB. A guest
with 4096 MB does not boot. On a macOS 26.7.2 host OpenAVB logs `iLLB
container accepted`, `iLLB decompressed` and `virtual firmware prepared`, and
the virtual machine stops at once (`VZErrorDomain` 1, "The virtual machine
stopped unexpectedly"), so `vm create` ends with "Boot check ended before the
guest connected"; on a macOS 27.2 host it keeps running and vphoned never
answers within the 300 s first boot check. That is the same stop the userspace debugging section below
records for a watch guest at 2048 MB. With the ten iBEC and LLB patches back
on (`FirmwarePatchSetCatalog.minimalBootChainPatches`, as before 2026-11-01)
the same guests boot at 4096 MB. AVPBooter, iBSS, TXM and the restore ramdisk
stay stock, and the rest of `minimal` (the signed `launchd.plist` instead of
the `launchd_cache_loader` gate, the kernel sets named for userspace
debugging) is unchanged.

The regression sweep for bundle 2.15.0 plus `main` at 58368476 created every
machine with `--cpu 4 --memory 4096` on Mac mini M4 hosts (Mac16,10, 16 GB),
one VM per row:

| Host macOS | Bundle | Guest | Memory | Result |
| --- | --- | --- | --- | --- |
| 26.7.2 | `main` 58368476 | iPhone17,3 26.6.2 23G90, cloudOS 23E5207q, `minimal` | 4096 MB | stops after `iLLB decompressed`; `vm config --rom apple` reaches the iBoot banner but no vphoned in 120 s |
| 26.7.2 | `main` 58368476 | Watch7,18 26.4 23T240, cloudOS 23E244, `watchos` | 4096 MB | stops on the first boot check |
| 26.7.2 | release 2.15.0 (iBEC and LLB patched) | iPhone17,3 26.6.2, `minimal` | 4096 MB | first boot, vphoned ping |
| 26.7.2 | release 2.15.0 | Watch7,18 26.4, `watchos` | 4096 MB | first boot, vphoned ping |
| 27.2 | `main` 58368476 | iPhone17,3 26.6.2, `minimal` | 4096 MB | no vphoned within the 300 s first boot check |
| 27.2 | `main` 58368476 | iPhone17,3 26.6.2, `minimal` | 8192 MB | two boots, vphoned `device.info` 26.6.2, no panic |
| 27.2 | this change | iPhone17,3 26.6.2, `minimal` | 4096 MB | two boots, vphoned `device.info` 26.6.2, no panic |
| 27.2 | this change | Watch7,18 26.4, `watchos` | 4096 MB | two boots, vphoned `device.info` 26.4, no panic |

Neither preset installs the roothide bootstrap: `irisin-cli` is refused as a
bad executable on a stock kernel, with release 2.15.0 as with `main`, so
`--bootstrap` is not part of these presets' checks.

Which LLB patch the smaller guest needs, and why memory matters to a stock
LLB, is open. Until it is known, a stock boot chain is not the default for a
preset that can be created with less than 8192 MB.

## Userspace debugging on `minimal`, watchOS and HomePod (2026-11-02)

`system-debugserver-cfw-install` re-signs the guest's `/usr/libexec/debugserver`
(strips `seatbelt-profiles`, sets `task_for_pid-allow`, ad hoc) in `cfw install`,
which `minimal` never runs. `filesystem-exp-debugserver` makes the same change in
the restore-image merge, before the reseal, so the new hash lands in the
regenerated static trust cache. Both stages share the entitlement transform
(`CustomFirmwareDebugserver.attachEntitlements`) and are a logged no-op when the
system ships no debugserver. The merged iPhone17,3 26.5, Watch7,18 26.4 and
HomePod Software 27.0 systems all ship one. A watch's debugserver also carries an
arm64_32 slice the signer cannot rewrite, so the merge thins it to arm64e first.

The entitlement alone does not let debugserver run or attach on `minimal`'s stock
kernel and TXM: AMFI asks TXM for developer mode and kills it ("Developer mode is
disabled, task_for_pid-allow is disallowed"), and an enrolment from the guest does
not survive a forced reboot. The `userspace-debugging` feature
(`FirmwarePatchSetCatalog.userspaceDebugging`) is the smallest set found to attach
to a system daemon and read its memory:

| Part | `minimal` / `watchos` | HomePod (`cfw install`) | Why |
| --- | --- | --- | --- |
| debugserver | `filesystem-exp-debugserver` | `system-debugserver-cfw-install` | The re-signed debugserver. |
| launchd | `filesystem-exp-launchd_jetsam_panic_guard` | `system-launchd-boot-jetsam_panic_guard_bypass` | See below. |
| kernel | `kernel-cfw-task_for_pid`, `kernel-boot-task_conversion_eval`, `kernel-cfw-debugger`, `kernel-boot-port_to_map`, `kernel-boot-proc_security_policy`, `kernel-boot-cred_label_update_execve` + `kernel-boot-hook_cred_label` | already in the preset | Task port for a process the caller does not own, and its conversion; the debugger gate `task_for_pid` checks; no panic converting the port to a vm_map; the per-process policy; the platform label and the MACF hook that reaches it. |
| TXM | `txm-boot-developer_mode_bypass`, `txm-cfw-debugger_entitlement`, `txm-boot-sel42_29` + `txm-cfw-get_task_allow` | already in the preset | Developer mode on without enrolment; selector 42's debugger entitlement check; the target's get-task-allow byte where selectors 42 and 41 read it. |

A part names one patch per delivery, and a preset takes the first its sets
declare. `standard` already has every part, so Launchpad offers no box there. The
Apple TV presets get none either: `cfw install` refuses debugserver and launchd
patches not validated for tvOS (`FirmwareGuestPatchResolution`), and the feature
checks that list. HomePod's list now admits the two, as validated below.

**AMFI patches are not needed.** `kernel-boot-amfi_trustcache` and
`kernel-boot-amfi_execve` were in the first cut "should debugserver run outside
the image's trust cache". It doesn't: the re-sign is in the resealed trust cache.
(`kernel-boot-amfi_execve` is part of `kernel-boot-cred_label_update_execve` since
3.4.6.) An iPhone17,3 26.5 `minimal` guest without them launches the re-signed
debugserver from launchd and attaches.

**launchd's jetsam guard.** With developer mode on, the host's CoreDevice (a
`minimal` guest pairs with the Mac over the NAT) mounts Xcode's personalized
Developer disk image whenever a developer service needs it, for example
`xcrun devicectl device info processes`. `MobileStorageMounter` mounts
`Xcode_iOS_DDI`, launchd loads its daemons, and launchd kills init:
`initproc exited -- ... jetsam property category (Daemon) is not initialized`.
Observed on the first boots of an iPhone guest without the patch (and in an
earlier `minimal-ctf` machine's log). `standard` avoids it with
`system-launchd-boot-jetsam_panic_guard_bypass`; on `minimal` launchd is in the
sealed system, so `filesystem-exp-launchd_jetsam_panic_guard` applies the same
`CustomFirmwareJetsamPatcher` change in the merge. With it, the same
`devicectl` call mounts the DDI, `dtappserviced` starts, and the guest stays up.
The cause turned out to be the device tree, not launchd: see "Answers for
vphone600's syscfg placeholders" below, whose
`devicetree-exp-syscfg_placeholders` is on in `minimal`. The guard stays a
part of Userspace debugging, where it costs nothing.
On HomePod, launchd is patched for the persona adapter, which returned before
the jetsam verb; `cfw install` now applies both to the one copy.

To make the feature selectable without a preset of its own, `minimal` and
`watchos` name the two kernel sets and select nothing from them. The pipeline
builds a kernel patcher only when the plan turns on a patch from those sets (the
research board's kext mix targets the kernelcache too, so the target alone does
not say), so a plain `minimal` kernel stays stock. A feature is only a list of
patch identifiers: turning it on is `--allow` for each, and `fw patches` reports
it (`features` in `--json`, with `available` and the patches for the active
preset) so Launchpad's patch sheet offers one box without declaring a patch
itself. On an installed `minimal` VM a kernel patch is reported as delivered by
a restore, not by `cfw update-kernel`, which refuses a VM whose system was
customised before its restore.

Validation (Launchpad `vm create` with the feature's patches allowed, then a
launchd job running `/usr/libexec/debugserver 0.0.0.0:<port> --attach=<configd>`
and LLDB over gdb-remote: attach, `(int)getpid()` evaluated in the target, 16
bytes of its code read):

| Guest | Preset | Kernel and TXM | Result |
| --- | --- | --- | --- |
| iPhone17,3 26.5 (23F77) / cloudOS 26.5 (23F75) | `minimal` | 22 kernelcache (2 base + 20 cfw) and 9 TXM records | developer mode `enabled`; attach to configd in 6.8 s; DDI mounted by `devicectl`, no panic |
| Watch7,18 26.4 (23T240) / cloudOS 26.4 (23E244) | `watchos` | 22 kernelcache (2 base + 20 cfw) and 9 TXM records on the watch mix | developer mode `enabled`; attach to configd in 10.3 s; the watch is not paired with the Mac, so no host DDI mount |
| AudioAccessory5,1 27.0 (24J361) / cloudOS 26.4 (23E5207q) | `homepod-mini` | preset's own | attach to configd in 4.3 s; Xcode has no DDI for its board |
| iPhone11,6 18.6 (22G86) / cloudOS 18.6 (22G86) | `minimal` | 22 kernelcache (2 base + 20 cfw) and 9 TXM records, with the iOS 18 finders | developer mode `enabled`; attach to configd in 1.1 s; after pairing, `devicectl` mounted the DDI, no panic, attach still works |

On iOS 18 the feature needs the iOS 18 kernel and TXM finders of
`feature/ios18-standard` ("Find the standard kernel patches in the iOS 18
research board kernels", "Find the LLB rootfs and TXM CFW patches on cloudOS
18"). Without them `fw patch` stops at TXM: on cloudOS 18.6 the developer-mode,
debugger and get-task-allow sites are not found. The iOS 18 row ran with those
two commits on top of this branch.

On a stock boot chain (`minimal` and `watchos` with no iBEC or LLB patch, and
the launchd_cache_loader gate off; 2026-11-02) the feature works the same: the
same 22 kernelcache and 9 TXM records, `iBEC: no patches` and `LLB: no
patches` in the patch log, the stock LLB booting the patched kernel and TXM to
SpringBoard (iPhone17,3 26.5) and Carousel (Watch7,18 26.4) with vphoned up and
developer mode `enabled`, and LLDB attached to configd through the re-signed
debugserver, evaluated `(int)getpid()` and read 16 bytes at its pc. The watch
guest needed more than 2048 MB: at 2048 MB a stock LLB, with or without the
feature, stops the VM after `iLLB decompressed`; at 8192 MB both boot.

## The trusted darwinOS environment and runtime cryptexes on `minimal` (2026-11-10)

`filesystem-exp-trusted_darwinos` (feature `trusted-darwinos`, restore image
set, off in `minimal`; skipped on a watch) restores an iPhone or iPad guest in
the trusted darwinOS environment and adds cloudOS's `/usr/bin/cryptexctl`, so
cryptexes can be installed at runtime. Details and the REM flag table:
[Firmware/trusted_darwinos_cryptexes.md](../Firmware/trusted_darwinos_cryptexes.md).

| Where | Off (every preset until now) | On |
| --- | --- | --- |
| Hybrid build identity | `Ap,OSEnvironment` dropped by `FirmwareManifest.buildEraseIdentity` | `0x06` written back by the merge's manifest rewrite |
| AP TSS request | no environment (libtatsu 1.0.5 does not copy the tag) | `Ap,OSEnvironment = 6`, sent by `vphone_tss_add_os_environment` whenever the identity has it |
| Device tree at boot | default environment | iBoot applies `/osenvironments/trusted-darwinos`: `/chosen/darwinos-security-environment = 6` |
| Static trust cache | cryptexctl's: scanned entries `0xC0`, base entries copied as they are (`0x00`), so some CDHashes twice | one entry per CDHash and hash type, every one `0xC0` (`TrustCache.allowingBothRestrictedExecutionPhases`) |
| System volume | — | `/usr/bin/cryptexctl` from the cloudOS OS image, staged by `fw prepare` (`VPhonePCCCryptexctl`) |
| `launchd.plist` | as the vphoned step leaves it | also without `com.apple.mobile.NRDUpdated`, whose update-brain trust cache panics TXM in environment 6 (`0xF3 \| 4`) |

No kernel, TXM or boot chain byte changes. A `standard` guest restored with the
tag and Apple's stock trust cache panics in launchd ("not allowed for
Restricted Execution Mode state"), which is why the patch belongs to the restore
image, whose trust cache is rebuilt anyway. The temporary cloudOS restore that
recovers the GPU driver now also sends cloudOS's own `Ap,OSEnvironment`.
In environment 6 AMFI enables Developer Mode only in its research build; the
research-board kernel mix takes AMFI from the release kernel, so a research-board
guest has none (the note has the disassembly). Giving it back was tried and
dropped: TXM runs only platform code there (the note, "Developer Mode").

iOS 27.0.1 with cloudOS 26.4 panicked in environment 6 (dyld mounted no OS
cryptex, launchd found no libSystem; 2026-11-12), and the box was refused for
iOS 27 and later. That pairing boots a 26.4 TXM under iOS 27 binaries, which
only `standard`'s TXM patches make work and `minimal` leaves stock. iOS 27.2
with cloudOS 27.2 boots in environment 6 with cryptexes (2026-11-13), so the
refusal is gone; the note has the versions checked.

## `minimal` under `vphone-hv`: the root hash iBoot forwarded (2026-12-19)

Every machine on the Minimal preset panicked at its first boot since 3.0
(#1110), created as the user or under `sudo`:

```
import_iboot_forwarded_roothash:4051: importing root hash (basesystem ? 0)...
apfs_extract_root_hash_arm:14739: could not retrieve system-volume-auth-blob from device tree
panic: "Failed to find the root snapshot. Rooting from the live fs of a sealed volume is not allowed on a RELEASE build" @apfs_vfsops.c:2913
```

A normal boot runs no iBoot, and iBoot is what hands the kernel the System
volume's root hash. What APFS reads, from `kernelcache.release.vphone600`
(cloudOS 26.4, apfs-2811.100.177):

- `import_iboot_forwarded_roothash` calls `apfs_extract_root_hash_arm` for
  `system-volume-auth-blob`, which copies `/chosen/system-volume-auth-blob` as
  it is. `handle_eval_roothash` reads it as the `isys` payload: the hash length
  at `+0xc`, the hash from `+0x10`. The kernel does not authenticate the blob
  again; the image4 checks in the kext (`validate_payload_and_manifest`) are
  for mobile-asset root hashes.
- `fs_lookup_root_snapshot_name` takes the root snapshot's name from
  `/chosen/root-snapshot-name` (at most `0x100` bytes, a C string). Without it,
  `apfs_find_named_root_snapshot_xid` finds no default root snapshot and the
  mount panics as above. With the root hash alone the guest still panicked,
  after `fs_lookup_root_snapshot_name:375: disk1s1 failed to get
  root-snapshot-name from DT`.
- The restore writes the personalized root hash to Preboot as
  `<boot-manifest-hash>/usr/standalone/firmware/root_hash.img4` (`isys`; a
  208-byte payload: version 2, hash type 1, length `0x20`, the hash) and names
  the System volume's sealed root snapshot `com.apple.os.update-` followed by
  the hash in uppercase hex (`diskutil apfs listSnapshots` on the restored
  volume: `com.apple.os.update-B723638D…5570A8`, the payload's 32 bytes).

`vphone-hv` now does what iBoot does. `forward_system_volume_root_hash`
(`vphone_hv_boot.c`) reads `root_hash.img4` from the staged firmware, checks the
header, and sets `system-volume-auth-blob` to the payload and
`root-snapshot-name` to `com.apple.os.update-<HEX>`. Staging
(`VPhoneHypervisorBootPlanner.stageFirmware`) copies `root_hash.img4` from
Preboot and records `system-volume-root-hash=` in `.staged-manifest`. Firmware
staged before (3.1.0) has no such line, so the next launch stages it again.

Checked on an M4 with iPhone17,3, iOS 26.6.2 (23G90) on cloudOS 26.4
(23E5207q), Minimal: the machine 3.1.0 had made, launched with this build,
restaged its firmware (`system-volume-root-hash=root_hash.img4`), logged
`authenticate_root_hash:699: disk1s1 successfully validated on-disk root hash`
and had vphoned answering after 17 s.
