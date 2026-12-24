[GPU Acceleration in the Guest](../gpu_acceleration.md)

# Is the GPU in use

## The GPU Is in Use

The guest's Metal device is `Apple Paravirtual device GPU`. Each guest process
that uses Metal has a host `com.apple.gpusw.ParavirtualizedGraphicsGPUTask`
process that replays its commands on the host GPU through the host's own AGX
driver.

The issue's check, extended with a compute pass (a 2048×2048 RGBA16F texture, 64
`sin`/`cos` iterations per pixel) and run as a command-line tool:

| | Guest | Host (M5 Pro) |
| --- | --- | --- |
| GPU time for the pass, warm | 2.3–3.8 ms | 2.0–3.3 ms |
| Empty command buffer, commit and `waitUntilCompleted` | 0.12–0.27 ms | 0.02 ms |
| Compile from source and build the pipeline, warm | 80–220 ms | 265 ms uncached |
| The same, first time in a boot | 4.3–8.3 s | — |

GPU work runs at about native speed. A synchronous round trip costs six to
thirteen times the host's, and the first compile in a boot is slow.

The device reports `MTLGPUFamilyCommon3` and argument buffers tier 1, and no
Apple family or Metal 3. An app that requires those sees a lesser GPU than the
host has.

## `device: (null)` Outside an App

Reproduced on 26.6.2 with the tool run as root from a launchd job:

```
kernel: System Policy: MetalTest(648) deny(1) iokit-open-user-client AppleParavirtDeviceUserClient
kernel: IOUC AppleParavirtDeviceUserClient failed sandbox in process pid 648, MetalTest
MetalTest: Failed to create an IOGPUDevice... IOServiceOpen returned kIOReturn(0xE00002E2)
```

A 26.x sandbox knows nothing of the research board's paravirtual devices. An
app's container profile lets the app open the GPU's user client; the platform
policy every other process falls under does not. So Metal works in apps and in
the system UI, and a daemon or a command-line tool gets no device. The same gate
refused, on the same guest:

| User client | Refused to |
| --- | --- |
| `AppleParavirtDeviceUserClient` (Metal) | the command-line tool |
| `AppleVideoToolboxParavirtualizationUserClient` (video decoder) | `com.apple.WebKit` |
| `AppleVirtIONeuralEngineDeviceUserClient` (Neural Engine) | `spotlightknowledged`, `callservicesd` |
| `IOSurfaceAcceleratorParavirtClient` (scaler) | `vphoned` |

On a 27 base this gate is already off: `kernel-boot-iouc_sandbox_gate` is
boot-essential there, because 27 refuses backboardd its framebuffer. The patch
`kernel-cfw-paravirt_user_clients` makes a narrower edit on a 26.x or 18.x base,
and `standard` turns it on (see "On in `standard`" below). With it, on
`gpuaccel-ipad`, the tool prints `device: Apple Paravirtual device GPU` and the
console holds no `failed sandbox` line at all.

### Narrow by class name

The patch does not flip the whole gate. The deny block ends by logging
`IOUC %s failed sandbox in process %s`, and its first `%s` is the class name —
already in `x0` as a C string eight bytes before the fail-log `adrp`. The patch
overwrites that `ldr Xt, [sp, #imm]` with a branch to a code cave that reads the
first eight bytes of the class name, and branches to the gate's NotPermitted
allow target only when they equal one of four prefixes — `ApplePar`, `AppleVid`,
`AppleVir`, `IOSurfac` (AppleParavirt\*, AppleVideoToolboxParavirt\*,
AppleVirtIO\*, IOSurfaceAcceleratorParavirtClient). Any other class runs the
displaced `ldr` and falls through to the real deny, so every other sandbox denial
stays. The cave's fixed words are verified by clang/as assembly and a capstone
round-trip; the two position-dependent branches come from `ARM64Encoder`. The
anchor is the fail-string xref, the NotPermitted allow target and the deny-entry
`cbnz`, the same three the broad gate uses; the declaration is
`kernel-cfw-paravirt_user_clients` (sites `.redirect` and `.cave`).

Verified on a fresh iPad Pro guest (`narrowtest-ipad`, 26.6.2, both opt-in
patches on): it boots, and a plain command-line tool prints

```
RootDomainUserClient IOServiceOpen -> 0xe00002e2 (denied)
Metal device -> ALLOWED
```

— the paravirtual GPU opens from a daemon context while a non-allowlisted client
is still refused. It first shipped off in `standard`, as a per-VM choice; it is
now on, for the reason below.

What it does not change: HLS video in Safari already played at the stream's
60 frames per second without it, with `mediaplaybackd` at 9% of a core and
`videocodecd` at 4%, so WebKit being refused the decoder is not a visible cost
there.

### On in `standard`

`standard` stopped blocking the patch on 2026-10-04. The case put forward for it
was `cameracaptured`, measured on an iPadOS 26.6.2 guest with the old
`standard`. **Corrected the same day:** the crash below is not the gate
refusing the GPU. `cameracaptured` already has a Metal device (its preload
returns early without one), and it dies on a bug in the paravirtual driver's
heap textures, which the patch does not touch ("Heap Textures Have No CPU
Layout" below). What was observed:

- At every boot it prewarms its capture shaders
  (`FigCapturePreloadShadersInternal` → CMCapture `PrewarmThreadSafeSBPs` →
  NRFV3 `-[NRFProcessorV3 prewarm]`) and dies with SIGSEGV at `0xc` inside
  `AppleParavirtGPUMetalIOGPUFamily`. launchd restarts it, and it crash-loops.
- While it does, the first process to touch the AVCapture defaults blocks on a
  synchronous XPC to it (`AVCaptureProprietaryDefaultsSingleton` →
  `csr_ensureClientEstablished`). When a guest app starts recording, that process
  is SpringBoard: Control Center's sensor indicator builds an
  `AVCaptureDeviceDiscoverySession` on the main thread, and the guest UI freezes.
  `audiomxd`'s recording `StartIO` waits 18 s on the same path, and the first
  recording after boot fails.

What stops the crash is `libvcamcaptured` skipping that prewarm, below. The
patch stays on in `standard` for what #22 asked: a daemon or a tool on a 26.x
or 18.x guest gets the GPU and the other paravirtual devices an app already
reaches.

**What this widens.** The edit is at the IOUserClient sandbox gate only. A
process whose own sandbox profile refuses `iokit-open-user-client` for a class
whose name begins with `ApplePar`, `AppleVid`, `AppleVir` or `IOSurfac` is now
let through that gate; every other class is still refused there. The checks a
driver makes itself (entitlements in `newUserClient`, its argument validation)
are untouched; the MACF check before this gate was already opened by
`patch_iouc_failed_macf` (JB-10). The match is on the first eight bytes of the
class name, so it admits every class with one of those prefixes, not only the
four named in the table above: on this research board that means the
paravirtual GPU and device clients (`AppleParavirt*`), the paravirtual
VideoToolbox decoder (`AppleVideo*`), the VirtIO drivers (`AppleVirtIO*`, among
them the Neural Engine) and IOSurface's clients (`IOSurface*`, the root
client as well as the paravirtual accelerator). Who gains: daemons, command-line
tools and system XPC services that run under the platform profile or a profile
of their own — `cameracaptured`, `com.apple.WebKit` processes,
`spotlightknowledged`, `callservicesd`, `vphoned`, and anything a researcher
runs from a shell or a launchd job. Apps gain nothing: their container profile
already opens these devices. On which bases: 26.x and 18.x. On 27 the patch
skips by version, because the boot-essential `kernel-boot-iouc_sandbox_gate`
already opens every user client there, so a 27 guest is unchanged.

**Why that is acceptable for `standard`.** These are research VMs, already
running with the sandbox hooks stubbed and the trust cache admitting anything;
this gate is what still stopped a daemon from opening a device an app opens
freely. The devices are the guest's own paravirtual hardware, their host side
is a per-VM ParavirtualizedGraphics task or the VM process, and every app on the
guest already reaches them, so the attack surface they expose is already
exposed. The narrow patch is still the right shape on 26.x: the broad
gate-off would open `RootDomainUserClient` and every other client too, which
nothing here needs.

A VM that wants the old behaviour unticks the patch
(`vphone-cli fw set-patches <vm> --block kernel-cfw-paravirt_user_clients`) and
re-patches.

The patch was introduced opt-in as `kernel-exp-paravirt_user_clients` and renamed
`kernel-cfw-paravirt_user_clients` when `standard` turned it on, as the naming
rule in `Skills/authoring-patch-sets/SKILL.md` requires. A VM whose
`PatchSelection.plist` still names the old identifier gets `unknownPatch` from
`fw patch` until that entry is removed.

## Settings That Do Nothing Here

Both are private properties of `VZMacGraphicsDeviceConfiguration`, tried on
`gpuaccel-ipad` across restarts and not kept in the code.

- `_enableProcessIsolation = false`. The guest still had ten host GPU task
  processes and the same pacing: Settings 98% on time either way, Safari 70%
  against 68%, Today View 87% against 88%.
- `_deviceFeatureLevel`. The default, 0, already gives what the highest level,
  5 (the framework logs it as "2027"), gives: Common3 and argument buffers tier 1. Level 1
  ("2022") takes both away.

## Reproducing the Check

The tool is the issue's snippet built for the guest:

```zsh
xcrun -sdk iphoneos clang -arch arm64e -miphoneos-version-min=17.0 -fobjc-arc -O2 \
    -framework Foundation -framework Metal -framework QuartzCore -o MetalTest MetalTest.m
codesign -s - -f MetalTest
```

Copy it with `files.write` (`encoding: base64`), `files.chmod` it to 755, and run
it from a launchd plist with `RunAtLoad` and `StandardOutPath` loaded through
`services.load`. `/var/tmp` is emptied at every boot.
