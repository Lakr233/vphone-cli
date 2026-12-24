[Developer disk images on virtual guests](../developer_disk_images.md)

# Compatibility and custom mounts

## Guest compatibility and the first patch to try

The existing [DeviceHub investigation](../devicehub_screen_viewing.md) already
records successful mounting on iOS 27 after this fix:

```c
fcntl(fd, F_SETPROTECTIONCLASS, 4) == -1 && errno == EPERM
    => retain failure return, change errno to ENOTSUP
```

`cryptexd` accepts ENOTSUP as a filesystem without protection-class support.
It treats other failures as fatal. The existing interpose in
`VPhoneGuestComponents/DeviceHubFix/libdevicehubfix.c` changes only that
command/error pair. The prior iPhone failure explicitly named `copy asset:
im4m` and `staging failed`, matching Olive's stranded first asset.

That library currently ships with `system-launchdaemons-boot-environment`.
The HomePod preset blocks it, and `homePodSupportedGuestPatches` excludes it.
Olive's live files and receipt agree. Merely checking a patch box cannot
bypass the installer's supported-platform filter.

Recommended implementation, not yet performed:

1. Capture the original HomePod staging error, or instrument just this
   protection-class operation in a disposable test guest.
2. Extract the staging compatibility into a separately selectable guest patch,
   with a small cryptexd-only TVOS-compatible payload or a semantic executable
   patch. Preserve signing entitlements and support undo/receipt accounting.
   Avoid enabling the complete iPhone launchd environment or the unrelated
   display/GPU portions of DeviceHubFix on HomePod.
3. Admit the declaration in the HomePod patch resolver and preset, mirror the
   shipped/built-in preset changes, and update the binary patch comparison.
   Use the existing supported injection/load-command mechanism; an arbitrary
   launchd environment variable may be stripped for a platform binary.
4. Restart the test guest/connection so the outstanding install cannot hide
   the result. Retry ordinary CoreDevice preparation and observe every stage.

The older personalized-image route has additional known hybrid compatibility
requirements: DiskImages2 ABI/notification-port repairs, mount syscall sandbox
admission, and `diskimagesiod`'s mount-completion gate. See the existing
`KernelCustomFirmwarePatchDiskImages2.swift`,
`KernelCustomFirmwarePatchSandboxExtended.swift` and
`CustomFirmwareDiskImage.swift` implementations and their validation in
`Research/0_binary_patch_comparison.md` (JB-28, JB-09, binary patch 13).
Olive's receipt includes `kernel-boot-di2` and `kernel-boot-sandbox_ext`, but
not `system-diskimagesiod-cfw-is_mount_complete`. Receipt membership alone
does not establish all DI2 subrecords emitted. These are **possible later
or alternate-route requirements**, not the demonstrated current failure.

## What a custom mount must reproduce

Read-only inspection of the installed tvOS cryptex payload finds 15 launchd
jobs. Its cryptex info requires Developer Mode and mount path
`/System/Developer`, with identifier `com.apple.MobileAsset.DDI` and bundle
version 27.2.48.0. Executable paths in its plists are absolute under that
mount point.

| Payload job | Advertised remote service | Purpose |
| --- | --- | --- |
| dtappserviced | com.apple.coredevice.appservice | Apps, processes, launches, executable spawning |
| dtdeviceinfod | com.apple.coredevice.deviceinfo | Extended device and DDI information |
| dtdebugproxyd | com.apple.coredevice.debugserverproxy | Debugger connection |
| testmanagerd | com.apple.dt.testmanagerd.remote | XCTest |
| dtfileserviced | com.apple.coredevice.fileservice.control/data | File operations |
| dtremotedisplayd | com.apple.coredevice.displayservice | Screen streaming |

The first three services require the host client's respective
`canInstallCustomerContent`, `canRetrieveDeviceInfo` and
`canDebugApplicationsOnDevice` CoreDevice entitlements and use RemoteXPC.
The testmanager service uses a different transport declaration and requires
`com.apple.private.dt.testmanagerd.client`. Root privileges in the guest alone
do not replace these protocol/service relationships.

A TSS-free prototype would need to:

1. Attach/graft compatible DDI contents at the required path, accounting for
   the hybrid kernel's filesystem/driver interfaces.
2. Admit the executables and frameworks (trust cache or another working guest
   code-signing path), preserving entitlements/platform identity needed by
   debugserver and other privileged services.
3. Activate the launchd jobs, publish their RemoteServices through remoted,
   and provide the DDI metadata and notifications CoreDevice expects.
4. Demonstrate that the host accepts that state, discovers the services and
   completes the intended operations after reconnect and reboot.

Neither copying files into `/System/Developer` nor changing a host DDI-ready
flag proves these requirements. Ordinary `launchctl bootstrap` may help with
step 3, but whether it reproduces native cryptex activation completely has
not been tested. A signature-verification bypass must be located at an actual
failing check; there is no established universal one-instruction DDI bypass.
On Olive, retaining the already successful ticket path eliminates much of
this custom registration work.

## Validation and remaining limits

The next implementation is successful only when all relevant layers pass:

1. Guest staging finishes, a cryptex is persisted/registered, and the DDI
   contents are accessible at `/System/Developer`.
2. `devicectl device info ddiServices` returns current metadata; the device
   reports DDI services available and gains the payload's capabilities.
3. Device details, process listing and file operations complete through
   CoreDevice. Launch and attach to a compatible test executable and verify
   a breakpoint/continue cycle. Test XCTest separately if required.
4. Repeat after reboot and reconnect; verify no stalled original install or
   cached device record is supplying a false positive.

Mounting enables services, not every Xcode feature on every product. HomePod
is classified as homePod/tvOS, and Xcode's target/product support still
applies. The iPhone persona-lookup and DeviceHub policy fixes documented
elsewhere are separate from DDI installation. Device-support symbol
extraction also needs valid shared-cache page hashes after cache patching;
the existing maxSlide research records a mounted/usable device still taking
minutes to debug when extraction silently failed. Do not report a successful
app install as proof of debugging, XCTest or screen streaming.

Answered: Olive's selected image/variant, successful personalization,
transferred assets, current stop layer, missing existing compatibility fix,
payload service requirements, and a concrete first implementation path.
Unresolved: Olive's exact staging errno, completion after that repair,
individual HomePod developer features, and a fully working TSS-free mount.

## Evidence and reproduction

Read-only host/device commands and one normal DDI-preparation request were
used. No guest patch, preset, host security setting or device identity was
changed. Owned read-only DDI mounts were detached. CoreDevice REA sessions
were closed. The normal preparation request remained pending on the host
after the CLI timeout; no daemon was killed to clear it.

Local scratch evidence from this investigation:

- `/tmp/vphone-ddi-devices.json`: device snapshot (includes other devices;
  avoid publishing it wholesale).
- `/tmp/vphone-ddi-preferred.json`: preferred platform DDIs.
- `/tmp/vphone-ddi-host.log`: host selection/TSS/install timeline; contains
  ticket material, so this report retains only relevant excerpts.
- `/tmp/vphone-ddi-coredevice.sample.txt`: stack sample showing remote wait.
- `/tmp/vphone-ddi-olive-mount.json`: explicit request timeout.
- `/tmp/vphone-guest-ddi-findings.md`: read-only RPC observation ledger.
- `/tmp/olive-ddi-cryptexd-history.log`: recovered historical cryptexd entries
  from the partial archive at `/tmp/olive-ddi.logarchive`.
- `/tmp/vphone-ddi-protocol-evidence/tvos-ddi-plists.json`: payload job and
  version metadata inventory.

REA/Hopper identified CoreDevice SHA-256
`00bf7055ace3517b0e4c03b12a462eeabed02a17da0b0cc4951e3bd3e56eb48a`
and CoreDeviceService SHA-256
`a145f8a1500a38dbe034152efd0654982c1cd04744880ae0de145018425318ab`.
Framework procedure inventory evidence:
`ev_9058d198e572ac8904a2ad449cb676de67062de74ec490712b0b5060e549d8a2`;
candidate-selection pseudocode:
`ev_b13dc4b37d833b85dcdaccf545f0c01869c83dc115f59912c0039ab1d15baaaa`;
metadata ordering pseudocode:
`ev_25df22cb149029957eb22e1611fb9972e465ed7824e1783f8b87c00a32252ebd`;
service protocol-path pseudocode:
`ev_b92b52e8f2a9478bf1545a61d3a195ceaa881389264a7759fc05f5598bf7c7b9`.
These are static observations; the host logs and sample separately establish
the executed path. Hopper's Swift pseudocode has substantial recovery noise;
no exact ranking or unsupported code path is claimed from it.
