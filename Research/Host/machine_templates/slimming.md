[Machine templates](../machine_templates.md)

# Slimming and offline trim

## Never booting once frozen

The P0 measurement: booting a template after clones exist raised one clone's
private bytes from 0.42 GB to 0.80 GB, and every later clone would inherit
that boot's state. Three layers keep a frozen template from booting:

1. `VPhoneLibrary.bundle(named:)` accepts only a machine name (one component,
   no leading `.`), so no verb taking a machine name reaches `.templates`.
2. `vm launch` checks `VPhoneMachineTemplates.requireBootable`.
3. `VPhoneBootCommand.validate`, which `vphone-vm` runs on its arguments,
   checks it too, DFU included: a folder directly in `.templates`, a frozen
   record, or an unreadable one is refused. A machine in a staging folder may
   boot; the setup boot runs there.

A staging machine's control socket,
`<library>/.templates/.building-<id>-<uuid>/<id>/vphone.sock`, is about 125
bytes for `~/.vphone/machines`, past the 104 bytes of `sun_path`.
`VPhoneUnixSocket.withAddressablePath` binds (in `vphone-vm`) and connects
(`VPhoneUnixSocket.connect`, so every host client) through a symbolic link to
the socket's folder inside a fresh 0700 folder under `/tmp`, removed right
after; the kernel follows the link, so the socket is the one at the long path.

## Slimming switches

`VPhoneTemplateSlimmingRequest.resolve()` maps the switches of `vm create`
and `vm template setup` to the key's slimming:

| Switches | trim | setup boot | services | groups | removed apps |
| --- | --- | --- | --- | --- | --- |
| none (`--slim on`) | `defaultTrim`: `standard/1/en,zh,zh-Hans` | yes | trimmed | none | list C (10 apps) |
| `--slim off` | none | yes | none | none | none |
| `--service-profile none` | default | yes | none | none | list C |
| `--remove-apps off` | default | yes | trimmed | none | none |
| `--keep-apps a,b` | default | yes | trimmed | none | list C minus a, b |
| `--accounts-off` | default | yes | trimmed | `accounts` | list C |
| `--trim conservative` | `conservative/1` | yes | trimmed | none | list C |
| `--keep-languages ja` | `standard/1/en,ja` | yes | trimmed | none | list C |

List C: `com.apple.AppStore`, `Home`, `tv`, `news`, `facetime`, `MobileStore`,
`MobileSMS`, `games`, `findmy`, `Passbook` (P0 and P1 verified each stays
removed across a respring and a reboot on 27.0). Camera stays for camera
passthrough checks; Phone lives on the System volume and vphoned refuses it.
Contradictions are refused, all at once: `--slim off` with any slimming
switch, `--accounts-off` without the trimmed profile, `--keep-apps` naming an
app outside list C or with `--remove-apps off`, an unknown or reserved tier
(`aggressive`), `--keep-languages` with a tier that removes no language data,
an unknown profile. `--keep-languages` alone means `--trim standard` keeping
those languages.
`--no-template` takes no slimming switch; `--template <id>` takes them only to
check them against the template.

`trimmed` is the service list measured for the guest's iOS, and vphoned has
one for iOS 26 and 27 (`GuestServiceProfile.supportedMajors`, mirrored by
`VPhoneTemplateSlimmingRequest.trimmedServiceProfileMajors`; see
[`service_trimming.md`](../../Guest/service_trimming.md#ios-26)). Elsewhere
`services.profile.apply trimmed` refuses ("No trimmed service list for iOS
25"), which would fail a build at service-profile, after the restore and most
of the setup boot. So `VPhoneMachineTemplateSlimming.fitted(toIOSVersion:)`
turns `trimmed` into `none` on such a version, where the key is made
(`VPhoneMachineTemplateKeys.key`) and in `vm template setup`, and
`--accounts-off`, whose group is part of the list, is skipped too, with a
notice on stderr to keep JSON reports clean. iOS 26 templates had `services
none` until the 26 list
existed (2026-10-09); they now take `trimmed` like iOS 27 ones, so their key
changes and a 26 template built before is no longer found for a default
create, only for `--service-profile none`.

Launchpad leaves its service switch enabled and its arguments unchanged
(issue #679, 2026-10-23). A known unsupported version in the selected IPSW
name is only an advisory: New Machine shows the compatibility note and an
alert, without blocking creation or changing file/app choices. An unknown
name makes no support claim. The actual decision is made by the existing
`fitted(toIOSVersion:)` path, from IPSW manifests/template records for key
resolution and from `restore-info.json` for standalone setup, never from a
filename. Both paths use services `none` and no extra groups on unsupported
versions, so the template key matches what setup does and retries converge.
The guest's direct `services.profile.apply trimmed` RPC remains strict.

Validated with 16 core slimming tests and CLI `find --json` against manifest
fixtures with misleading names: 18.6.2 in a 27.0-named IPSW gives `none`
and no groups with a stderr notice; 26.0 in an 18.6.2-named IPSW keeps
`trimmed` and `accounts`. JSON output remains parseable in both cases.

`--slim off` still has a setup boot: skipping Setup and waiting for
first-boot work are not slimming. Without them every clone would start at the
Setup screen and write its own first-boot state (P2 measured 3.2 GB per clone
after seven minutes, P0 0.35 GB with a setup boot). It deletes the orig-fs
snapshot too, which is harmless (CFW's rename and `cfw update-environment`
do not use it) and is what lets an offline trim free its space. The sign-in
follow-up daemons stay on with `--slim off`; a template that went through
`setup.skip` has no follow-up item for them to show (P0).

The services the key promises are fixed per template, although vphoned can
switch the profile on a running machine: a clone of a trimmed template starts
trimmed without a reboot of its own, and `services.profile.apply none` undoes
it on that clone.

## Offline trim

Code: `VPhoneKit/VPhoneCoreKit/Bundle/VPhoneSystemTrim.swift` (tiers, the
versioned list, path rules, applying a trim to a volume root by descriptor,
reading the disk layout) and
`VPhoneExecutable/VPhoneCommand/VPhoneCommand/VirtualMachine/VPhoneMachineTemplateTrimmer.swift`
(attach, mount, trim, unmount, detach, record). Tests:
`VPhoneKit/VPhoneCoreKitTests/Bundle/SystemTrimTests.swift`.

List version 1, paths relative to the System volume:

| Tier | Entry | Selection |
| --- | --- | --- |
| conservative | `usr/standalone/update` | its contents (243 MB SU ramdisk, 114 MB baseband firmware) |
| standard | `System/Library/PreinstalledAssetsV2/RequiredByOs/com_apple_MobileAsset_SharingDeviceAssets` | the folder |
| standard | `System/Library/NanoTimeKit/FaceBundles` | its contents |
| standard | `System/Library/LinguisticData` | children `RequiredAssets_<lang>.bundle` whose `<lang>` is not kept |
| aggressive | reserved (other languages' `.lproj`, Health, some fonts) | refused: not validated |

These are the deletions measured and booted on 2026-10-07/08 (see
`Research/Guest/template_snapshot_deletion.md`). Never listed: the dyld
shared cache and its `.symbols` (the CFW cache patcher resolves symbols from
it), ML models, `/Applications`. Changing an entry raises
`VPhoneSystemTrim.listVersion`.

The key value is `<tier>/<list version>[/<kept languages>]`, `none` without
trim. The kept languages default to `en,zh-Hans,zh` (`zh` is the bundle
`zh-Hans` shares); English is always kept. A machine already trimmed takes
only the same trim again, or a heavier tier after `conservative`
(`VPhoneSystemTrimSpec.canFollow`).

How it runs, without root:

1. Refuse a running machine (`VPhoneBundleActivity.requireStopped`), a frozen
   template or a folder directly in `.templates`, and a machine with a
   `TemplateSource.plist` (its blocks are the template's; deleting files would
   free nothing).
2. `diskutil image attach -noMount Disk.img` (`Disk.img` must be a regular
   single-link file, owned by the invoking user under sudo). `diskutil` takes
   no image-class key and needs none: it attaches the headerless image as raw
   and, with `-noMount`, mounts none of its volumes. A failed attach is read
   for a device all the same, and one is ejected.
3. The `Apple_APFS` partition from the attach output (`<device>\t<content>`
   lines; the synthesized container's `Apple_APFS_Container` and
   `Apple_APFS_Volume` lines are skipped), its `APFSContainerReference`
   from `diskutil info -plist`, and the one volume whose `Roles` contain
   `System` from `diskutil apfs list -plist`, after checking the
   container's physical store is that partition. No slice numbers.
4. `diskutil mount -mountOptions nosuid,nodev,noowners,nobrowse -mountPoint
   <mkdtemp 0700 folder in /private/var/tmp>/system <volume>`. A user who
   attached the image may mount it this way; as root it works the same.
5. Pin the mount point by descriptor, check `f_mntfromname` is the volume,
   and refuse unless `System/Library/CoreServices/SystemVersion.plist` exists.
6. Delete each entry through `VPhoneConfinedDirectory`: every component is
   opened `O_NOFOLLOW`, a link on the way or a volume change is refused, a
   link at the leaf is deleted as a link, and each target must pass
   `VPhoneSystemTrimSpec.permits` first. Bytes removed are the `st_blocks` of
   what went, a second hard link counting as nothing; each entry is logged.
7. Unmount (`force` as a fallback) and `diskutil eject` the image's disk (a
   forced `diskutil unmountDisk` and a second eject as the fallback, the form
   macOS 15 also accepts) on every way out, then record `Steps.TrimTier`.

### The snapshot dependency

The trimmed blocks stay allocated until the guest deletes the
`orig-fs.disabled.rn-*` snapshot `cfw install` left; the host cannot (SIP,
`-69863` even as root). Only the setup boot does it
(`apfs.snapshot.delete`). Two rules follow:

- `VPhoneMachineTemplateSlimming.problems`: a key with a trim but no setup
  boot is refused before anything is built. Every key `vm create` resolves
  has the setup boot (`--slim off` included), so this guards keys built by
  hand; `--trim` defaults to `standard`.
- `VPhoneMachineTemplateSteps.problems`: `freeze` and `adopt` refuse a trim
  whose `SnapshotDeleted` is false. Refused rather than warned about: such a
  template costs exactly what an untrimmed one does while its clones have
  lost the files, and its key would promise savings it never made.

### Measured

2026-10-08, iPhone17,3 iOS 27.0 (24A435) / cloudOS 26.4, created by
Launchpad (bundle 2.7.0 local, standard preset) and stopped after its first
boot; `vm template trim p3-src --tier standard` from a build-directory
`vphone-cli`, as the user, no root:

| Entry | Removed | Bytes |
| --- | --- | --- |
| `usr/standalone/update` | 16 items | 361.7 MB |
| `…/com_apple_MobileAsset_SharingDeviceAssets` | the folder | 237.6 MB |
| `NanoTimeKit/FaceBundles` | 76 bundles | 147.9 MB |
| `LinguisticData` | 57 `RequiredAssets_*` bundles (en, zh-Hans, zh kept) | 418.7 MB |
| total | | 1.17 GB |

The run took 4.7 s. `Disk.img` went from 35,977,296 to 35,977,880 blocks:
the snapshot keeps everything, as expected. A second run removed nothing; a
conservative trim afterwards and `aggressive` were refused, and so was
`vm template adopt --force` (trim without snapshot deletion). The machine then
booted through Launchpad to the Setup greeting with vphoned answering and 258
apps registered, no panic. With P4's snapshot deletion the 2026-10-07
prototype returned 1.19 GB for the same deletions
(`Research/Guest/template_snapshot_deletion.md`), and so did a full build's
setup boot, read off the System volume (that note's "Reclaim in a template
build"). Where these paths sit among the System volume's 16 GB, and why the
other large items are never trimmed, is in [disk space](../disk_space.md).

`vm delete` of the second of two machines cloned from a template printed
`note: template 2246f982776c (~18.92 GB) is no longer used by any machine; …`;
the first printed nothing, and `vm template list` showed `machines using it:
p3-a, p3-b`, then `none`. The size is the template's allocated bytes,
blocks it shares with other files included.
