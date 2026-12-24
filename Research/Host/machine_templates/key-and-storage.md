[Machine templates](../machine_templates.md)

# Key, storage and disk use

## Key

Everything a clone inherits and could not change without a restore:

| Field | Source for a create | Source for `adopt` |
| --- | --- | --- |
| device | `VPhoneIPSWCache.guestDevice` of the iPhone IPSW (and `--device`) | `config.plist` `guestProductType` |
| iOS version and build | iPhone IPSW `BuildManifest` | `restore-info.json` `ios` |
| cloudOS version and build | cloudOS IPSW `BuildManifest` | `restore-info.json` `cloudOS` |
| preset | `--preset` | `PatchPlan.plist` `Preset` |
| boot-chain plan digest | immutable restore-time patches of the resolved preset + normalized explicit boot-chain overrides (`--block`/`--allow`) | `PatchPlan.plist` `SelectedPatches`, `PatchSelection.plist`, `Parameters` |
| bundle series | omitted in format 3 (empty string); legacy format 1/2 only | omitted in format 3 |
| restore revision | `VPhoneMachineTemplateKey.currentRestoreRevision` (`1`) | `1` (format 3+); `0` on legacy format 1/2 |
| disk size (decimal GB) | `--disk-size` | `Disk.img` length |
| slimming: trim, setup boot, service profile, service groups, removed apps | the slimming switches (below); the trim as `VPhoneSystemTrimSpec.keyValue` (`standard/1/en,zh,zh-Hans`) | `Template.plist` steps `vm template trim` and `vm template setup` recorded, else nothing done |
| format version | 3 | 3 |

The identifier is the first 12 hex digits of the SHA-256 of one
`name=value` line per field in a fixed order (`canonicalDescription`); a test
pins one value against `shasum`. Any change to what a field means raises the
format version instead, so old templates stop matching rather than matching
wrongly. Format 2 added `service-groups`; Format 3 dropped `series=` in favor
of `restore=<restoreRevision>` (while keeping `series=` when hashing format-1/2
keys so existing frozen templates still load) and narrowed
`bootChainPlanDigest` to immutable post-restore choices (`.filesystem`,
`.manifest`, `.sep`, unshipped presets, and explicit per-VM boot-chain
overrides), because direct-boot Preboot components (`kernelcache`, `TXM`,
`SPTM`, `DeviceTree`) and guest environment patches are now updated offline via
`vm template upgrade` (`VPhoneTemplateUpgrader.swift`, `cfw update-preboot` /
`VPhoneCustomFirmwareInstaller.updatePrebootComponents`, and unprivileged
`.environmentOnly`) without booting the guest or needing IPSWs. When the bundle
version advances (`VPhoneBundleVersion.compare(current, built) == .orderedDescending`),
every active and available Preboot component is re-patched from
`FirmwareOriginals/` (catching implementation edits even when patch IDs did not
change), the staged copy is verified clean before atomic `RENAME_SWAP`
(`renamex_np`), and `PreviousIdentifiers`/`PreviousBuilds` preserve lineage for
existing clones. Older bundles never downgrade a template built with a newer
bundle. DFU-only stage loaders (`AVPBooter`, `iBSS`, `iBEC`, `LLB`,
`RestoreRamDisk`, `RestoreTrustCache`) are ignored in post-restore drift checks
because `vphone-hv` direct-boots from `Preboot` / `hv-fw/`.

The plan digest hashes sorted patch identifiers and the preset's parameters.
For a shipped preset these are the enabled patches that nothing can change
after the restore (`.firmware(.filesystem)`, `.manifest`, `.sep`) and any
identifier the catalog does not know (an external set's, counted to be safe);
the explicit boot-chain overrides of the machine are added. For a preset that
is not shipped, which can change under the same identifier, every enabled patch
counts except those of the DFU-only loaders. Up to format 2 it hashed every
boot-chain patch. The preset itself is a field because `standard` and
`experimental` also differ in `guest.identity`, which only a full
`cfw install` writes into Preboot.

Not in the key: CPU, memory, screen, network, unlock at startup. They are
`config.plist` settings that `vm create` sets on the clone.

A machine Launchpad created with boot-chain overrides has a digest of its
own, so it never serves a create without them. Launchpad builds a template
with the boot-chain overrides only and applies guest overrides to the clone
(see Lifecycle), so no template carries a guest override in its
`PatchSelection.plist`. A template's staleness check
re-resolves with the template's own `PatchSelection.plist`.

## Storage

```
<library>/.templates/
  <id>/                       frozen template: a machine folder + Template.plist
  .building-<id>-<uuid>/<id>/ a build in progress, or one that failed
  .lock-<id>                  flock(2) held while <id> is built
```

- Same volume as the machines, so a clone is a `clonefile`; hidden, so
  `VPhoneLibrary.scan` (`.skipsHiddenFiles`) and with it `vm list` and
  Launchpad never list a template.
- `Template.plist`: `Identifier`, `Key`, `Created`, `BuiltWithBundleVersion`,
  `BootChainBundleVersion`, `SourceMachine` (the name a derived mDNS name
  follows from), `Frozen`, `FrozenAt`, `Build` (a UUID set each time a template
  is frozen or adopted), `Steps` (`SnapshotDeleted`, `SetupDone`,
  `ServiceProfile`, `ServiceGroups`, `RemovedApps`, `TrimTier`, and
  `UnregisterAttempts`: the removed apps vphoned had to unregister more than
  once, with the count; not part of the key),
  `Sources` (`IPhone`, `CloudOS`: the IPSW sources a `vm create` build or
  `vm template adopt --iphone-source … --cloudos-source …` named; not part of
  the key). `vm template find` and `vm create` resolve a request's builds
  the same way, without downloading (`VPhoneMachineTemplates.resolveBuilds`,
  `VPhoneMachineTemplateKeys.resolveBuilds`): from the IPSWs when both are
  local files or cached, else from the newest template recorded with the
  same sources (`templates(builtFrom:device:in:)`). A local path that no
  longer exists counts as not here (`VPhoneIPSWCache.localArchive` answers
  nil); a local file that is not an IPSW is still an error. `vm create`
  downloads only when no template matches and it has to build one, so
  Launchpad can offer to delete a template's IPSWs and a CLI create clones
  without them. Until 2026-10-09 `vm create` resolved through
  `VPhoneFirmwarePreparer.resolveSources` first and downloaded both IPSWs
  (about 13 GB) before it looked for a template, and `find` failed with "IPSW
  not found" for a deleted local IPSW (Launchpad 2.9 end-to-end test, B3 and
  B4).
- `TemplateSource.plist` in a machine cloned from a template: `Identifier`,
  `Build` (the template's `Build`), `Cloned`. A plain `vm clone` keeps it
  (the copy shares the template's blocks too); `vm export` excludes it (an
  import shares nothing). `VPhoneMachineTemplates.usage` maps each template to
  the machines (and templates adopted from such machines) cloned from it.
  The identifier alone does not say that: a template deleted and built again
  with the same key gets the same identifier and shares nothing with the
  clones of the old one. A clone counts for a template only when
  `VPhoneMachineTemplateSource.isClone(of:)` says so: both `Build`s equal, or,
  when either side has none (records written before 2026-10-09), `Cloned` no
  earlier than the template's `FrozenAt` (else `Created`). Until then the
  rebuilt template counted the old build's clones as its users, in `vm
  template list/show`, Launchpad's "N machine(s) use it" and the delete notes
  (PR #633 retest, N1). `vm template list/show --json` add `build` and
  `frozenAt`. `vm list --json` and `vm info --json` report each clone's
  `template` and `templateMatch` (`current`, `earlierBuild` or `deleted`,
  `VPhoneMachineTemplates.match`), and Launchpad's inspector shows that
  instead of reading `TemplateSource.plist` and `Template.plist` itself (see
  [Rules Launchpad shares with the CLI](#rules-launchpad-shares-with-the-cli)).
  `vm template list/show` print the users with the template's
  allocated size; `vm delete` of the last machine cloned from the template
  that exists now prints a note to delete it (`unusedTemplate(after:in:)`;
  deleting a clone of an earlier build prints nothing), never deleting it
  itself. `vm template delete` says what the deletion frees
  (`VPhoneMachineTemplates.deletionNote`, from `usage` read before it), from
  facts it has: with machines using the template, it names them and says the
  blocks they share stay allocated until they change them or are deleted;
  with none, "no machine uses it now; deleting frees its blocks (a local Time
  Machine snapshot may keep them until it expires)". It cannot know whether
  the template was cloned before and the clones deleted, so it no longer says
  "no machine was cloned from it", and a local snapshot can keep the blocks,
  so it no longer says "its space is free now" (retest B8). `--json` (with
  `--force`) prints `deleted`, `path`, `machines`, `blocksFreed` and the
  same `note`.
- `vm rebase <vm> --onto <id>` takes a template as the base
  (`VPhoneDiskRebaseBase.resolve`; a machine with that name wins). It only
  reads and clones the template's image, and writes no `TemplateSource.plist`
  into the rebased machine: that machine shares disk blocks but keeps its own
  SEP storage and identity, so `usage` does not count it. Rebasing a clone of
  a template onto that template, or onto another clone of the same `Build`,
  frees nearly nothing; the command notes it and reports such blocks as
  already shared (`F_LOG2PHYS_EXT`, see [disk rebase](../disk_rebase.md)).
- A build happens in `.building-<id>-<uuid>/<id>/` and is frozen by writing
  `Frozen = true` and one `renamex_np(RENAME_EXCL)` to `.templates/<id>`. A
  listed template is always complete; a race with another build of the same
  key fails the rename and leaves the build unfrozen.
- `freeze` and `adopt` refuse unless `Steps` produced the slimming the key
  promises, and refuse a trim whose `SnapshotDeleted` is false
  (`VPhoneMachineTemplateSteps.problems`).
- `freeze` and `adopt` remove the restore tree (`iPhone*_Restore`): a template
  never keeps it. `vm create` removes it before the trim whatever
  `--keep-artifacts` says and warns that the flag keeps it only with
  `--no-template`; `adopt` says it removed it.
- A clone drops `Template.plist`, `Snapshots/` and `vphone.sock`.

## Disk use

Launchpad shows each machine's and template's **Exclusive** size beside what
its files allocate (`st_blocks`): the blocks no other machine or template in
its libraries holds, what deleting it frees. `VPhoneLaunchpadDiskMeter`
measures every machine and template folder of every library in one pass
(templates are found as `.templates/<12 hex>`, builds left out): each file's
data ranges come from `SEEK_DATA`/`SEEK_HOLE` and `fcntl(F_LOG2PHYS_EXT)`
(`VPhoneLaunchpadDiskExtents`), and a sweep over the range ends of all
folders, per device, credits a stretch covered by exactly one folder to it.
Blocks a folder's own files share (its `Snapshots/`) count once, as its own; a
file the volume does not map (a compressed one) counts its allocated size.

It does not use APFS's private size (`ATTR_CMNEXT_PRIVATESIZE`), which
Launchpad used at first: a Time Machine local snapshot shares every block
that existed when it was taken, so after each hourly snapshot every machine's
and template's private size read 0 until it wrote again (Launchpad 2.9
end-to-end test, B7), and users read that as "deleting it frees nothing".
Those blocks are freed once the snapshot expires (Time Machine keeps hourly
local snapshots for 24 hours), so the extent comparison counts them as the
folder's own, and the help text says a local snapshot can keep them until
then. macOS has no public per-file "held by a snapshot" figure to show the
difference: `tmutil` and the volume's purgeable size are per volume.

Cost, measured 2026-10-09 on clones of a booted 64 GB sparse machine image
(21.6 GB allocated, 123,030 physical ranges): 0.08–0.11 s to map one image,
3 ms for the sweep over three of them, 0.27 s for a first pass over three
folders, 4 ms for a pass that maps nothing. A file is mapped again only when
its size, mtime or ctime changes; the pass runs off the main actor at most
every 30 s, with a 15 s mapping budget after which the rest is mapped on a
later pass (those folders show no exclusive size meanwhile).

Mapping opens the file (`O_EVTONLY`), and while it is open `lsof` lists
Launchpad for the image. `cfw install` refuses a disk someone holds, and
until the change below `vm stop` signalled every holder (SIGINT, and SIGKILL
to whoever was left at its timeout). The retest of PR #633 (N2) found
Launchpad mapping running machines' images about every 30 s, so a forced
`vm stop` could kill Launchpad. Launchpad therefore opens a machine's files only when
`VPhoneLaunchpadDiskAccess` allows it: no `vm launch` of its own still runs
for the machine (starting, running, stopping), the last `lsof` names no other
process for its disk, and Launchpad has no operation on it (a creation, a
template build, an export, an install or update, a shutdown or stop) or on a
whole library (an import, a template deletion). Templates are opened unless a
library-wide operation runs or a creation is saving or cloning one (below). It asks again right before
each file is mapped, so a machine started during a pass is not opened. Any
other machine keeps the ranges last mapped, and a stopped one is opened only
when a file's size, mtime or ctime changed since then: once after each run.
Launchpad leaves its own process out when it asks `lsof` which machines run.
A `vphone-cli` started outside Launchpad, or a root process `lsof` does not
show to the user, in the ~0.1 s a changed stopped image is being mapped can
still see it held.

What a holder is decides what the CLI does with it
(`VPhoneProcessHolder`, by `proc_pidpath`). Only `vphone-vm` (any copy of the
bundle) and Virtualization's VM service
(`Virtualization.framework/…/com.apple.Virtualization.VirtualMachine`) run a
machine. `vm stop` asks the machine's `vphone-vm` (found by `--config`) with
SIGINT, or, without one, the VM processes holding its disk; after the timeout
it SIGKILLs only VM processes still holding the disk or the `vphone-vm` of
that config, found again so a reused PID is not hit. Any other holder
(Launchpad's meter, Spotlight, a backup tool, a trim or rebase attaching the
image) is named and never signalled. Until 2026-10-09 `vm stop` SIGINTed every
`lsof` holder when it found no `vphone-vm` and SIGKILLed every holder left
after the timeout, so a stop that hit the meter's 0.1 s window could kill
Launchpad (PR #633 retest, N2). `cfw install`, `update-environment` and
`update-kernel` still refuse any other holder, as do snapshot, revert, adopt,
trim and the setup boot (`VPhoneBundleActivity.requireStopped`, over
`Disk.img`, `SEPStorage` and `nvram.bin`): a file another process has open is
not standing still. Their refusals name each holder (`process 900
vphone-launchpad`) and say when none of them runs the VM, so a reader is not
taken for a running machine.

A clone (`vm clone`, and `vm create --template` cloning a template) only reads
its source, so it waits out a holder that runs no machine: while every holder
is such a process and the control socket is not live, each of its two checks
(before and after the copy) asks again every 0.1 s for up to 2 s, then refuses
as before (`requireStopped(_:waitingForReaders:)`). A VM process holding the
source, or a live socket, refuses at once, so a clone still cannot take a
machine that is running or starting; a template is never booted. Writes keep
the strict check. In Launchpad 2.9.0 New Machine failed at its clone step with
"VM '<id>' is in use: … open in process <pid> vphone-launchpad": the adopt
step refreshed the machine list, the meter saw the new template folder, never
mapped, and opened its `Disk.img` just as `vm create --template` checked it;
retrying the step passed at once. Launchpad now also leaves every template
unopened while a creation of its own is at its adopt or clone step
(`VPhoneLaunchpadDiskAccess.templatesMayOpen`, asked before each file as
above), and the wait covers a mapping that was already under way, or another
reader, when the clone starts.

Launchpad judges the holders `lsof` lists the same way
(`VPhoneLaunchpadDiskHolder`, a copy of the `VPhoneProcessHolder` rule, since
Launchpad does not link VPhoneCoreKit; both are tested against one table, see
[Rules Launchpad shares with the CLI](#rules-launchpad-shares-with-the-cli)). Only a VM holder makes a machine
running. Until 2026-10-09 any holder did, so a `tail -f` on `Disk.img` showed
the machine as running and `vphone-launchpad-cli vm start` refused it as
"already running or busy" (PR #633 retest, L1). Any other holder leaves the
machine stopped. It still counts as held for the disk meter
(`VPhoneLaunchpadDiskAccess.isHeld`), and Launchpad refuses `cfw install`,
`update-environment` and `update-kernel` by name before the helper runs them.
`vm list` reports such holders as `diskOpenIn`. A start is not refused, because
`vphone-cli vm launch` does not refuse one either: Virtualization opens the
disk itself. The Launchpad CLI prints a note naming the holder.

Blocks shared with a file outside the libraries (a `cp -c` copy elsewhere)
count as the folder's own; the CLI's `vm template list/show` print only the
allocated size.

### Rules Launchpad shares with the CLI

PR #633 left two rules written twice, once in VPhoneCoreKit for `vphone-cli`
and once in Launchpad: which disk holder runs a machine, and whether a clone
came from the template that has its identifier now. Launchpad does not link
VPhoneCoreKit on purpose. It ships apart from `VPhone.bundle`, works with
every bundle of its series, and drives each machine through the `vphone-cli`
of the bundle that machine is bound to; VPhoneCoreKit is that bundle's
implementation and changes with every bundle build. Linking it (or a slice
of it, through a project reference from `VPhoneLaunchpad.xcodeproj` to
`VPhoneKit.xcodeproj`) would compile Launchpad's build-time copy of the rule
in place of the answer of the bundle it is talking to, and would pull the
kit's package graph (ArgumentParser, libarchive) into Launchpad's build. It
moves the copy into the linker rather than removing it. So, as of
2026-10-09:

- **Template match: asked of the CLI.** `vm list --json` already read each
  machine's `TemplateSource.plist` (`template`), and Launchpad already runs it
  every 5 s for each library. It now also reports `templateMatch`, decided by
  `VPhoneMachineTemplateSource.isClone(of:)` against the template that
  `VPhoneMachineTemplates.template(_:in:)` loads, and Launchpad only decodes
  it (`VPhoneLaunchpadMachine.templateOrigin`). Launchpad no longer reads
  either plist. The copy had already drifted: it took any frozen
  `Template.plist` whose identifier matched its folder, while the CLI also
  requires the key to match and the folder to load as a machine, so a
  damaged template counted as present in Launchpad and as deleted in the CLI.
  A bundle that does not report `templateMatch`, or reports a value this
  Launchpad does not know, leaves the Template row out. 2.9 was not released
  when the field was added, so it is part of the 2.9 series contract
  (`minimumBundleComponents`), not a new series.
- **Disk holder kind: one table, two copies.** Launchpad runs `lsof` itself
  over every listed machine on each refresh, every second while it waits for
  a machine it did not start to stop, and right before an operation that
  needs the disk, and it leaves its own disk meter out by PID. Asking
  `vphone-cli` would add a process and a library-wide `lsof` to every
  `vphone-cli vm list` for a ten-line path test that is a host fact, not bundle data.
  The two copies stay, and both are tested against
  `VPhoneKit/VPhoneCoreKitTests/VirtualMachine/ProcessHolderKinds.json`:
  `LaunchLayoutTests` checks `VPhoneProcessHolder.kind`, and
  `VPhoneLaunchpad/Tests/TemplatesTests.sh` checks
  `VPhoneLaunchpadDiskHolder.runsMachine` (running for `virtualMachine` and
  `virtualizationService`). Changing either copy without the table, or the
  table without both copies, fails a test.

Other places where Launchpad reads the bundle's own files or repeats its
values, found while doing this and left as they are: `config.plist`
(`diskImage` for `lsof`, `guestProductType` with a `FirmwareOriginals`
fallback, read in both `VPhoneLaunchpadMachine` and `VPhoneLaunchpadIPSWCache`),
`restore-info.json` (`variant`, for the unfinished-install check that
mirrors `vm launch`), the `.templates` layout for the disk meter, the
`vm delete` note text (`VPhoneLaunchpadTemplateNotice`), and New Machine's
removable apps and default languages, which repeat
`VPhoneTemplateSlimmingRequest.defaultRemovedApps` and
`VPhoneSystemTrim.defaultKeptLanguages`.
