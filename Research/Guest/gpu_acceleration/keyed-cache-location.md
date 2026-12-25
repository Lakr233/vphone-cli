[GPU Acceleration in the Guest](../gpu_acceleration.md)

# The keyed host cache: location and rollout

## Cache location and migration, 2026-10-20

The durable host cache now lives at `<machine>/ShaderCache`. For Lychee this is
`/Users/arbifox/.vphone/machines/Lychee/ShaderCache`. Guest Metal caches remain
inside the guest filesystem in `Disk.img`; this change relocates the host
ParavirtualizedGraphics cache only.

An initial symlink experiment preserved every file checksum but failed runtime
validation: the Virtualization service logged sandbox metadata denials for the
redirected path, and GPU task compilation rose to 1,525 events without updating
the relocated files. Symlinks are therefore not the shipped storage design.

Before creating the VM, `VPhoneShaderCache.prepare` uses the machine ECID and
the invoking user's Darwin cache directory to locate Apple's required working
directory, `com.apple.paravirtualizedgraphics-<decimal ECID>`. On first use it
copies an existing unmanaged directory intact into `ShaderCache`. It seeds a real
working directory from that durable snapshot before each boot. Because `vphone-hv`
configures `PGDeviceDescriptor` directly instead of through Virtualization, it
explicitly sets `PGDeviceDescriptor.cachePath` to `VPhoneShaderCache.Session.workingURL`
(including on warm snapshot restores and post-snapshot device rebuilds, and
omitting it in DFU mode); without `cachePath`, `PGRemoteTask` skips task-directory
setup and `ParavirtualizedGraphicsGPUTask` sets `FS_CACHE_SIZE=0`. On stop,
guest shutdown (`PSCI_SYSTEM_OFF`), or in-process restart, `VPhoneVirtualMachine`
tears down the hypervisor backend (`PGDevice`) on the main thread before
checkpointing the working copy and releasing the ECID lock, and the parent CLI
checkpoints again after `vphone-hv` exits. A `.host-ecid` file inside the
snapshot lets the unentitled CLI find only that ECID's working directory,
without a private Virtualization API or arbitrary stored host path.

Each transfer copies to a sibling staging directory, then replaces the entire
destination. Independently warmed `functions.list`/`functions.data` files are
never merged. Failed copies leave the prior snapshot intact. Permissions use
the shared host-file walker without following symlinks. Both roots must be real
directories. The local experimental alias was removed during validation;
production setup rejects aliases. An ECID lock stays held for the entire VM
session so concurrent launches cannot replace an active working cache.

Tests cover paired file preservation, checkpointing, repeated setup, a renamed
machine, host cache eviction/reseeding, whole-snapshot replacement, foreign
aliases, checkpoint failure, symlink rejection, concurrent launch exclusion and
hard-linked lock rejection. Initial relocation validation passed twelve
cache/permission tests and 61 targeted Task3, encoder and patch-selection tests,
plus the `VPhone` workspace build and bundle admission. The original 50 GiB
installer guard and, at that point, shipped Task3 preset defaults were unchanged.

All 14 existing Lychee `functions.list`/`functions.data` checksums matched the
initial move. With relocation bundle `2.10.1-local.12d3a7da`, two full boot/shutdown
cycles each passed five Settings rounds and Camera's foreground check. Each
recorded zero host GPU task compiles, zero guest compiles during the 55-second
collection, eight fixed host display compiles, eleven retained executable keys
and zero GPU resets. After the first shutdown, the framework working directory
was moved aside; the second boot restored it exclusively from the machine
snapshot and retained all eleven keys. After each shutdown, all 14 paired file
checksums matched between the working and durable trees. Neither run logged a
checkpoint error.

The first application-test window produced no new crash report. The second
produced one Passbook widget SIGTRAP: its exception and first eight fault frames
exactly match the previously documented FinanceKit assertion failure. A brief
third boot retrieved that report; Lychee was shut down afterward. These are
cache-location health checks, not animation smoothness benchmarks.
The durable snapshot is current after shutdown; changes made during a running
session reside in Apple's working directory until checkpointed. Killing both
VM and CLI can lose that session's new entries.

The unfinished Claude handoff and its probe directory are preserved outside
the checkout at `/Users/arbifox/.vphone/research/shader-cache-2026-10-20/`.
They are research artifacts, not bundle inputs or proposed PR files.
The `validation` subdirectory holds the relocation run captures, compilation
report, checksum manifests and build/test logs.

Deletion semantics correction: the first implementation imported the surviving
working copy whenever `ShaderCache` was missing, so deleting the durable folder
could silently restore the warmed host cache. A `.host-ecid` marker in the
working copy now distinguishes a managed cache from a first-use import. When
`ShaderCache` is missing and the working copy is managed, preparation starts
with an empty snapshot and replaces the working copy. Checkpointing also
respects a missing machine snapshot instead of recreating it at shutdown.
To regenerate the host cache, stop the VM, delete `<machine>/ShaderCache`,
then start the VM with the corrected bundle. Deleting it while the VM is
running does not evict shaders already loaded into memory; the reset takes
effect at the next boot. Guest Metal caches inside `Disk.img` are a separate
layer and are not cleared by this host-only reset.

The correction passes fourteen cache/permission tests, including deleting the
machine snapshot while the VM session is active and deleting it between boots.
The full bundle build and admission pass. In bundle
`2.10.1-local.ee7a374e`, the original machine snapshot was moved to an external
research backup while leaving Apple's managed working copy intact. The next
boot began with only `.host-ecid` in the machine snapshot and regenerated its
host caches: 607 GPU task compile events overall, 129 during five Settings
rounds. The following boot retained all seven newly generated task keys and
recorded seven GPU task compile events overall, one during Settings. Both had
zero guest compiles in the 55-second collection, eight fixed display compiles,
successful Settings/Camera foreground checks and zero GPU resets. All ten
paired cache file checksums matched after the second shutdown. The reset clears
the host layer; it does not promise visible lag or a fully cold guest layer.
The reset test window had no new crash reports. The warm window had one
Passbook widget report with the same exception and first eight fault frames as
the preexisting FinanceKit failure; a brief diagnostic boot retrieved it and
the VM was shut down again.
Captures and build/test logs are preserved beside the earlier validation under
`reset-validation`.

## Task3 enabled in Standard, 2026-10-20

Standard now enables the complete Task3 patch as
`kernel-cfw-paravirt_gpu_task3`, alongside the already enabled guest Metal cache
reuse marker. The shipped Standard plist and built-in fallback agree; tvOS and
tvOS 4K explicitly block Task3. The old experimental identifier maps to the new
one when reading VM selections, plans and receipts, preserving saved opt-outs
and recognizing kernels already installed by development bundles.

New Standard creations apply both layers automatically. The resolved kernel
patch is part of the template's boot-chain digest, so a template lacking Task3
does not satisfy the new Standard key. Existing machines need their new Core
Bundle bound, `cfw update-environment`, then `cfw update-kernel` while stopped.
Launchpad exposes both updates through its helper. No restore or data erasure
is involved. See `Documents/en/storage/shader-cache.md` for the user workflow.

This changes preset selection and record naming only; the four kernel writes
and runtime coverage above are unchanged. The direct kernel patcher default
remains false for reference-fixture callers; normal firmware pipelines set it
from the resolved plan. Older hosts remain untested.

Validation: 62 focused Task3, encoder, catalog and patch-model tests passed,
including Standard enablement, migration of the old identifier, explicit
blocking and tvOS exclusions. The complete `VPhone` bundle build and admission
check passed. The finished bundle's read-only `fw patches Lychee --json` report
recognized the existing Task3 kernel receipt as applied under the new name,
with `inPreset: true`, `wanted: true` and `pending: false`. No guest rewrite or
additional runtime boot was needed for this preset-only change.
