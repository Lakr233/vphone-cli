# Tier-4 Paravirtualized Accelerators, VirtualUSB, and Non-iOS Guest Families on Full-SIP `Hypervisor.framework` (`vphone-hv`)

**Date**: 2026-12-18  
**Host Environment Verified**: macOS 27.3 (`26C62`, `arm64`), System Integrity Protection **enabled** (`csrutil status: enabled`)  
**Scope**: Binary reverse engineering of `Virtualization.framework` (`com.apple.Virtualization.VirtualMachine.xpc`), host Apple frameworks/daemons/kernelcache, `fw-27.2` guest firmware, and `vphone-cli` sources — paired with live execution probes signed **only** with `com.apple.security.hypervisor = true`.

---

## Executive Summary & Full-SIP Feasibility Matrix

Every `vphone-hv` binary ships ad hoc signed with **only** the public `com.apple.security.hypervisor` entitlement (`VPhoneHypervisor/entitlements.plist`). By contrast, `Virtualization.framework` (`com.apple.Virtualization.VirtualMachine.xpc`) carries **30+ private entitlements**, including private ANE (`com.apple.ane.*`, `com.apple.aned.*`, `com.apple.private.ane.*`) and USB (`com.apple.usb.hostcontrollerinterface`, `com.apple.private.debug-usb.access`) entitlements.

Disassembly and live Full-SIP probes establish exact feasibility boundaries for every Tier-4 capability:

| Tier-4 Feature / OS Family | `VZ` Device / Class & VirtIO-PCI ID | Full-SIP Kernel / XPC Gate | Live Probe Result (`hypervisor` only) | Recommended `vphone-hv` Path under Full SIP |
| --- | --- | --- | --- | --- |
| **Paravirt VideoToolbox** | `_VZMacVideoToolboxDeviceConfiguration` / `AvpVideoToolboxDevice` (`0x1a03106b`, 2 VQs) | **None** for host session (`VideoToolbox` + `PGIOSurfaceHostDevice`) | **PASS** — `VTParavirtualizationHostSessionCreate` -> `0x0`, `TerminateAllSessionsMessage` -> `0x0` (48B `'vtpv'`), `DeliverMessageFromGuest` runs in-process | **Implement directly** in `vphone_hv_pci.c` + `vphone_hv_gpu.m` (VQ 0 `'subs'` + `PGIOSurfaceHostDevice`, VQ 1 async `'vtpv'` ring). Pairs with mixed guest `AppleVideoToolboxParavirtualization.kext` |
| **Paravirt Scaler** | `_VZMacScalerAcceleratorDeviceConfiguration` / `AvpM2ScalerDevice` (`0x1a0b106b`, 4 VQs) | **None** for `IOSurfaceAccelerator` paravirt selectors | **PASS** — `IOSurfaceAcceleratorCreate` -> `0x0`, `TransformSurface` -> `0x0` (`0x42424242` hardware copy), `ParavirtProcessGuestData` (`op=1,2`) -> `0x0` | **Implement directly** in `vphone_hv_pci.c` (GPA->VA translate + `IOSurfaceAcceleratorParavirtProcessGuestData` + DMA scatter copy-back). Pairs with guest `AppleM2ScalerCSCDriver` / `AppleM2ScalerParavirtDriver` |
| **Paravirt CoreAI (`macOS 27.3+`)** | `_VZMacCoreAIDeviceConfiguration` / `AvpCoreAiDevice` (`0x1a10106b`, 8 VQs) | `PVAIHostDevice` unguarded once `PGIOSurfaceHostDevice` is active; ANE XPC held inside `com.apple.ggml.PVAITask.xpc` | **PARTIAL PASS** — `PVAIHostDevice initWithDescriptor:` succeeds (`0x1012ebd70`) and dispatches commands (`replyLen=8`, status `0x4`), **but** guest kext `ParavirtualizedCoreAIDriver.kext` targets `MacOSX 27.3` | **Watch / optional for macOS guests**; iOS/cloudOS `vresearch101` guests do not carry `ParavirtualizedCoreAIDriver.kext` yet |
| **Paravirt ANE (Legacy VM)** | `_VZMacNeuralEngineDeviceConfiguration` / `AvpAppleNeuralEngine` (`0x1a02106b`, 2 VQs) | **HARD BLOCKED** — `aned` & `AppleH11ANEIn` check `com.apple.ane.iokit-user-access`, `com.apple.aned.private.*`, `com.apple.private.ane.privileged-vm-client` | **BLOCKED** — `getDeviceInfoDictionary:` returns `{success=1, h17g/h17s, 16 cores}`, **but** `echoDictionary:`, `_ANEClient echo:`, `_ANEClient compileModel:` return `{success=0}`/`0` (and `_ANEDeviceController` cannot open privileged VM controller without entitlement) | **Do not pass through raw ANE**. Keep guest ANE disabled (`ane-disabled=1`) / keep `DyldSharedCacheTextRecognitionANEPatcher`, or expose a high-level host CoreML service over VSOCK if needed |
| **Kernel `IOUSBHost` VHCI** | `IOUSBHostControllerInterface` (`AppleUSBUserHCI.kext`) | **HARD BLOCKED** — `csr_check(1)` enforces `com.apple.developer.usb.host-controller-interface` or `com.apple.usb.hostcontrollerinterface` | **BLOCKED** — `IOServiceOpen("AppleUSBUserHCIResources", 0..5)` returns `0xe00002c7`; `IOUSBHostControllerInterface` fails with `Code=-536870195` (`"Unable to connect to the kernel."`) | **`vphone-hv` cannot use it; a separately signed USB/IP client can (§5.4)** |
| **User-Space VirtualUSB (`--dfu`, `usbmuxd`, `XHCI`)** | `AvpVirtioUsbControllerDevice` (`0x1a01106b`, 4 VQs) + `XhciHostController` (`0x1a06106b`) | **None** (100% user-space PCIe BAR/VQ emulation + UNIX sockets + optional user-space `IOUSBHostDevice`) | **VIABLE** — Guest `OpenAVB.bin`, `iBSS`/`iBEC`, and iOS (`AppleVirtIOUSBDeviceController` + `AppleUSBDeviceMux` + `AppleSynopsysUSBXHCI`) already speak `0x1a01106b` and `0x0c0330` xHCI | **Implement user-space `0x1a01106b` controller** in `vphone-hv` bridging to an in-process `libirecovery` transport adapter (`VPhoneRestore`) for `--dfu`/`vm create`, plus a user-space `usbmuxd` socket for `ideviceinstaller` |
| **Non-iOS Apple OS Families** | `tvOS`, `HomePod`, `HomeView`, `watchOS`, `visionOS`, `iPadOS` | **None** beyond existing `vphone-hv` | Verified in `vphone-cli` codebase (`VPhoneGuestDevice.swift`, `DeviceTreeGuestDevicePatches.swift`, recipes) | **Fully supportable on `vphone-hv`**: reuse PV=3 kernel/ROM/DT contracts with family-specific DT properties, audio/key maps, and `vphone-hv`'s existing No-PAC `arm64` trampoline (`AppleTV5,3`) |

---

## 1. Apple (`0x106b`) VirtIO-PCI Hardware Registry in `Virtualization.framework`

Disassembling the `VzCore::Hardware` device factories inside `/System/Library/Frameworks/Virtualization.framework/Versions/A/XPCServices/com.apple.Virtualization.VirtualMachine.xpc/Contents/MacOS/com.apple.Virtualization.VirtualMachine` (`arm64e` slice) recovers Apple's proprietary PCI/VirtIO device table (Vendor `0x106b`):

| PCI Device ID (`[15:0]=0x106b`) | Recovered `VzCore::Hardware` C++ Class | PCI Class / Subclass / Prog-IF | Key VQs / Config | Guest Driver / Counterpart |
| --- | --- | --- | --- | --- |
| `0x1a01106b` | `AvpVirtioUsbControllerDevice` | `0x0c03fe` (USB Device Controller) | 4 VQs (`w6=4` via `0x10028909c`), MMIO config (`+0x400`/`+0x404` enable regs) | `OpenAVB.bin`, `iBSS`/`iBEC`, `AppleVirtIOUSBDeviceController` (`AppleUSBDeviceMux`, `muxNcm`) |
| `0x1a02106b` | `AvpAppleNeuralEngine` | `0x120100` (Processing Accelerator) | 2 VQs (`w2=2` via `0x1002a6980`), `"MMIO"` BAR, `_ANEVirtualPlatformClient` | `AppleVirtIONeuralEngineDevice.kext` (`AppleVirtIONeuralEngineDeviceUserClient`) |
| `0x1a03106b` | `AvpVideoToolboxDevice` | `0x120000` (Processing Accelerator) | 2 VQs (VQ 0 request + `'subs'`, VQ 1 `'vtpv'` notify), `VTParavirtualizationHostSession*` | `AppleVideoToolboxParavirtualization.kext` |
| `0x1a04106b` | `AvpHidBridgeDevice` | VirtIO bridge (`0x1a04106b` ID/subsys at `+0x50`/`+0x7c`) | Unified HID routing (`AvpHidKeyboard`/`Trackpad`/`TouchScreen`/`Button`) | `AppleVirtualPlatformHIDBridge` / `AFKHIDTBDevice` |
| `0x1a05106b` | `PciHostBridge` | `0x060000` (Host Bridge) | ECAM root host bridge | `IOPCIFamily` |
| `0x1a06106b` | `XhciHostController` | `0x0c0330` (USB xHCI Host Controller) | `ControlTransfer`, `IsochronousTransfer`, `BulkOrInterruptTransfer` | `AppleUSBXHCIPCI` / `AppleEmbeddedUSBXHCIPCI` |
| `0x1a07106b` | *(AVP auxiliary VirtIO device)* | `0xff0000` | 1 queue (`w6=1`) | Platform auxiliary device |
| `0x1a08106b` | `AvpFairPlayDevice` | `0xff0000` | FairPlay proxy | `AvpFairPlayDriver.kext` |
| `0x1a09106b` | `NvmExpress` | `0x010802` (NVMe) | Storage controller | `IONVMeFamily` |
| `0x1a0a106b` | `AvpBiometricDevice` | `0xff0000` | Biometric proxy | Guest BioKit bridge |
| `0x1a0b106b` | `AvpM2ScalerDevice` | `0x120000` (Processing Accelerator) | 4 VQs (`w6=4` via `0x10028909c`), `IOSurfaceAcceleratorParavirtProcessGuestData` | `AppleM2ScalerCSCDriver.kext` (`265.0.0`) + `AppleM2ScalerParavirtDriver.kext` |
| `0x1a0c106b` | *(VirtIO / PCI config entry)* | `0x00ff01` (header descriptor `0x0001_00ff_...` at `0x100365684`) | Config-table factory | Framework internal |
| `0x1a0d106b` | *(VirtIO-FS / Aux VirtIO device)* | Standard VirtIO (`[x19, 0x74] = 0x1a0d1af4`) | Queued worker (`dispatch_async_f` at `0x1001eba98`) | Framework internal |
| `0x1a0f106b` | `PciRootPort` | `0x060400` (PCI-to-PCI Bridge) | Secondary root port | `IOPCIFamily` |
| `0x1a10106b` | `AvpCoreAiDevice` | `0x120100` (Processing Accelerator) | 8 VQs (`PVAIHostDevice.numberOfQueues == 8`) | `ParavirtualizedCoreAIDriver.kext` (`PVAIDevice`, macOS 27.3+) |

Note on `VirtualMachine.xpc` entitlements verified via `codesign -d --entitlements :-`:
- USB: `com.apple.usb.hostcontrollerinterface`, `com.apple.private.debug-usb.access`
- ANE: `com.apple.ane.iokit-user-access`, `com.apple.aned.private.allow`, `com.apple.aned.private.adapterWeight.allow`, `com.apple.private.ane.mappingMutableWeightsBuffer.allow`, `com.apple.private.ane.privileged-vm-client`
- VideoToolbox & Scaler: **no** `VTParavirtualization*` or `IOSurfaceAccelerator*` entitlement exists on `VirtualMachine.xpc` (`com.apple.private.proreshw` is only for ProRes hardware access).

---

## 2. Paravirtualized VideoToolbox (`AvpVideoToolboxDevice` — `0x1a03106b`)

### 2.1 Binary Protocol & Wire Format (`0x10010a9a0..0x10010b188`)

1. **PCI Identity**: Vendor `0x106b`, Device `0x1a03` (`pci_subsystem_id` / `device_id` `0x1a03106b`), PCI class `0x120000` (`0x1002b05c8` sets class `0x12`, sub/prog `0x0000`).
2. **Virtqueues (`2` queues)**:
   - **Queue `0` (`Guest -> Host` Synchronous Request / Reply)**:
     - Host reads the readable descriptor chain into a `CMBlockBufferRef` via `CMBlockBufferCreateWithMemoryBlock` (`0x10010aabc`) + `CMBlockBufferGetDataPointer` (`0x10010aadc`).
     - **Optional `'subs'` Shared Surface Preamble** (`0x10010ab5c..0x10010afe8`):
       If payload size `>= 8` and `[0..3] == htonl(0x30)` (`48` bytes BE) and `[4..7] == 'subs'` (`0x73627573` LE / `"subs"` in wire order):
       - Bytes `+0x08..+0x2f` hold **up to 5 big-endian `uint64_t` surface mapping IDs** (`rev64` / `rev` at `0x10010af00..0x10010af14`).
       - Each nonzero mapping ID is resolved through the process-wide `[PGIOSurfaceHostDevice ioSurfaceHostDevice]` singleton (`retainSurfaceWithMappingID:`), which `vphone-hv` already instantiates in `VPhoneHypervisor/vphone_hv_gpu.m`.
     - Calls `VTParavirtualizationHostSessionDeliverMessageFromGuest(session, blockBuf, 0, surfaceRefs, mappingIDs, surfaceCount)` (`0x10010ac4c`).
     - Writes the **4-byte `int32_t` `OSStatus` return code** into Queue `0`'s writable descriptor chain (`0x10010ac60..0x10010ad60`) and returns `used_len += 4`.
   - **Queue `1` (`Host -> Guest` Asynchronous Notification)**:
     - Drained by host callbacks registered with `VTParavirtualizationHostSessionCreate(^(CMBlockBufferRef msg){ ... }, &session)`.
     - Shutdown emits `VTParavirtualizationHostSessionCreateTerminateAllSessionsMessage(&msg)`, which produces a **48-byte big-endian `'vtpv'` atom**:
       `00000030 76747076 42796521 00...` (`len=48`, `'vtpv'`, `'Bye!'`).

### 2.2 Live Full-SIP Verification (`probe_vt`)

Built and signed with **only** `com.apple.security.hypervisor = true` under Full SIP (`enabled`):

```text
=== probe_vt (Full SIP, com.apple.security.hypervisor only) ===
VideoToolbox dlopen=0x36d0f3fc8
syms: Create=0x1a93b2914 Invalidate=0x1a93b2b40 CompleteInvalidate=0x1a93b2c0c TerminateMsg=0x1a93b33c0 Deliver=0x1a96c30a8
VTParavirtualizationHostSessionCreate -> status=0 (0x0), session=0x1055210f0
TerminateAllSessionsMessage -> status=0, len=48 bytes=000000307674707642796521000000000000000000000000000000000000000000000000000000000000000000000000
VTParavirtualizationHostSessionDeliverMessageFromGuest(dummy) -> status=-19093 (0xffffb56b)
Session invalidated & released cleanly.
ParavirtualizedGraphics=0x36d15bed0 PGIOSurfaceHostDevice=0x2885b49b0 PGIOSurfaceHostDeviceDescriptor=0x2885b4960
[PGIOSurfaceHostDevice ioSurfaceHostDevice] -> 0x0
exit=0
```

- Notice `-19093` (`0xffffb56b`) is VideoToolbox's own internal protocol error (same code documented in [hevc_paravirtual_decoder_stall.md](../Guest/hevc_paravirtual_decoder_stall.md)) — confirming `VTParavirtualizationHostSessionDeliverMessageFromGuest` executed its real frame/command parser in-process with zero XPC/entitlement failure.

### 2.3 Guest Kext Status & `vphone-hv` Blueprint

- **Unmixed stock `cloudOS 27.2` `kc.raw` (137 kexts)**: does **not** include `AppleVideoToolboxParavirtualization.kext` (only `VideoProcessing` and `AppleParavirtIOSurface`).
- **Mixed guest kernelcache recipes (`KernelCacheMixer` mixing donor `vphone600_26.4_23E5207q`)**: explicitly include `com.apple.driver.AppleVideoToolboxParavirtualization` (`27.2_24B119`, `watch_27.2_24S116`, `homepod_26.5_23L471`). Furthermore, `VPhoneExecutable/VPhoneCommand/FirmwarePatcher/Kernel/CustomFirmwarePatches/Sandbox/KernelCustomFirmwarePatchParavirtUserClients.swift` already permits `AppleVideoToolboxParavirtualizationUserClient` in the guest IOUC sandbox gate.
- **`vphone-hv` Integration**:
  1. Add PCIe function `00:08.0` (Device `0x1a03`, Vendor `0x106b`, Class `0x120000`, `2` VirtQueues) in `VPhoneHypervisor/vphone_hv_pci.c`.
  2. Export a thin Objective-C bridge in `VPhoneHypervisor/vphone_hv_gpu.m` (which already holds `PGIOSurfaceHostDevice *`) resolving `[PGIOSurfaceHostDevice ioSurfaceHostDevice]`, calling `VTParavirtualizationHostSessionCreate`, retaining up to 5 BE mapping IDs on VQ 0 `'subs'`, and pushing VQ 1 notifications with MSI-X (`vphone_pci_msix`).
  3. On VM teardown/reset, enqueue the 48-byte `VTParavirtualizationHostSessionCreateTerminateAllSessionsMessage` buffer to VQ 1, then call `VTParavirtualizationHostSessionInvalidate` + `CompleteInvalidate`.

---

## 3. Paravirtualized Neural Engine & CoreAI (`0x1a02106b` & `0x1a10106b`)

macOS Virtualization implements **two completely distinct** neural/AI accelerator devices:

### 3.1 Device A: `AvpAppleNeuralEngine` (`0x1a02106b`, Legacy Privileged ANE)

- **Host transport (`0x1002aea90..0x1002aec90`, `0x1001c8c40..0x1001c9214`)**:
  - PCI Device `0x1a02106b`, Class `0x120100`.
  - Registers **2 VirtQueues** (`w2=2` at `0x1001c91f0`) plus an `"MMIO"` region.
  - Guest VQ requests call `[_ANEVirtualPlatformClient modelAction:queueIndex buffer:reqBuf bufferSize:reqLen]` in `ParavirtualizedANE.framework`, copying replies straight back into the writable descriptor chain.
- **Guest driver**: `com.apple.iokit.AppleVirtIONeuralEngineDevice` (`AppleVirtIONeuralEngineDeviceUserClient`, present in `vphone600` mixed recipes).

### 3.2 Device B: `AvpCoreAiDevice` (`0x1a10106b`, macOS 27.3 `ParavirtualizedCoreAI`)

- **Host transport (`0x1002b3728..0x1002b3950`, `0x1001273bc..0x1001288a0`)**:
  - PCI Device `0x1a10106b`, Class `0x120100`.
  - Wraps `ParavirtualizedCoreAIHost.framework` (`PVAIHostDevice` & `PVAIHostDeviceDescriptor`), configured with **8 VirtQueues** (`PVAIHostDevice.numberOfQueues == 8`) and a 46-byte (`0x2e`) serialized configuration block emitted to `writeDeviceConfiguration:` containing `TaskConfiguration` (`hostChipID`, `fileTransferChunkSize`, `gpuCoreCount`, `supportsSaveRestore`, `supportsGpu`, `supportsNeuralEngine`).
  - Commands use structured `Command` / `TaskMessage` / `TaskMessageReferencingSurfaces` envelopes with `restoreSeed` validation and delegate inference execution to an embedded XPC service inside the framework bundle: `/System/Library/PrivateFrameworks/ParavirtualizedCoreAIHost.framework/Versions/A/XPCServices/com.apple.ggml.PVAITask.xpc`.
  - Notably, `com.apple.ggml.PVAITask.xpc` carries its own Apple entitlements:
    - `com.apple.aned.private.allow = true`
    - `com.apple.aned.private.adapterWeight.allow = true`
- **Guest driver (`/System/Library/Extensions/ParavirtualizedCoreAIDriver.kext/Contents/Info.plist`)**:
  - `IOClass = PVAIDevice` (`IOVirtIOPrimaryMatch = 0x1a10106b`, `CFBundleSupportedPlatforms = MacOSX`, `LSMinimumSystemVersion = 27.3`, depends on `AppleVirtIO` + `AppleParavirtIOSurface` + `IOSurface`).
  - Not present in `vresearch101` / `vphone600` iOS or cloudOS kernelcaches.

### 3.3 Exact Host Entitlement Boundary (`/usr/libexec/aned` & Host Kernel `H11ANEIn`)

Inspecting `/usr/libexec/aned` and `/tmp/vphone_tier4_re/fw/host_kc.raw` clarifies the kernel and daemon gates:

1. `/usr/libexec/aned` XPC listener uses `serviceWithName:interface:delegate:requiresEntitlement:entitlementString:` and logs:
   `Rejecting XPC connection requests from client(%d) : missing entitlement(%@)`
2. `host_kc.raw` (`AppleH11ANEInterface`) checks client task entitlements including:
   `com.apple.ane.iokit-user-access`, `com.apple.private.ane.mappingMutableWeightsBuffer.allow`, `com.apple.ane.realtime-priority-client`, and related `com.apple.ane.*` / `com.apple.private.ane.*` keys.
3. `com.apple.Virtualization.VirtualMachine.xpc` explicitly carries:
   - `com.apple.ane.iokit-user-access`
   - `com.apple.aned.private.allow`
   - `com.apple.aned.private.adapterWeight.allow`
   - `com.apple.private.ane.mappingMutableWeightsBuffer.allow`
   - `com.apple.private.ane.privileged-vm-client`

### 3.4 Live Full-SIP Verification (`probe_ane`)

Key finding: `PVAIHostDevice.init(descriptor:)` calls `+[PGIOSurfaceHostDevice ioSurfaceHostDevice]` and force-unwraps (`cbz x0 -> brk #1` at `0x2d599e238`); calling it without initializing `PGIOSurfaceHostDevice` first immediately hits `EXC_BREAKPOINT`. Once `PGIOSurfaceHostDevice` is instantiated, live Full-SIP probing produces:

```text
=== probe_ane3 (Full SIP, com.apple.security.hypervisor only) ===
PVAIHostDevice=0x1012ebd70
  PVAI u64_op=0 len=44 -> replyLen=8 err=nil bytes=04 00 00 00 00 00 00 00 
  ...
  PVAI json_op=0..5 -> replyLen=8 err=nil bytes=04 00 00 00 00 00 00 00

_ANEVirtualPlatformClient=0x101300140 aneClient=0x7b1cd64280
  [_ANEVirtualPlatformClient echoDictionary:] -> {
    success = 0;
}
  [_ANEVirtualPlatformClient getDeviceInfoDictionary:] -> {
    ANEDevicePropertyIsInternalBuild = 0;
    ANEDevicePropertyNumANECores = 16;
    ANEDevicePropertyNumANEs = 1;
    ANEDevicePropertyTypeANEArchitectureTypeStr = h17g;
    ANEDevicePropertyTypeANESubTypeAndVariant = h17s;
    success = 1;
}
  [pubClient echo:dict] -> 0
  [privClient echo:dict] -> 0
  _ANEDeviceController(priv=NO)=0x7b1cc3d650 (priv=YES)=0x7b1cc3d6e0 sharedPriv=0x7b1cc3d710
  [pubClient compileModel:] -> 0 err=nil
  [privClient compileModel:] -> 0 err=nil
exit=0
```

- Additionally, `_ANEDeviceController` instances obtained via `controllerWithPrivilegedVM:` cannot initialize a host privileged-VM session without `com.apple.ane.iokit-user-access` / `com.apple.private.ane.privileged-vm-client` (calling `-start` unentitled traps; guarded off in final probe binary so all queries run to completion).

### 3.5 Practical Full-SIP Recommendation for `vphone-hv`

- **Direct `0x1a02106b` (`AvpAppleNeuralEngine`) passthrough is not viable under Full SIP** without Apple's private ANE entitlements (`com.apple.ane.iokit-user-access`, `com.apple.private.ane.privileged-vm-client`, `com.apple.aned.private.*`).
- Guest iOS/iPadOS on `vphone-hv` should keep `ane-disabled=1` (as `OpenAVB.bin` already sets) alongside `VPhoneExecutable/VPhoneCommand/FirmwarePatcher/DyldSharedCache/Patchers/DyldSharedCacheTextRecognitionANEPatcher.swift`, letting Vision/CoreML run cleanly on CPU + `PGDevice` Metal GPU. That patch makes TextRecognition compile its E5 models for the CPU; see [Accurate text recognition](../0_binary_patch_comparison/usb-bluetooth-ane.md#accurate-text-recognition-without-a-neural-engine).
- If macOS-style AI acceleration is needed later under Full SIP, the clean unentitled architecture is either CoreML host-side execution (`MLModel` over VSOCK) or evaluating `PVAIHostDevice` / `PVAITask.xpc` if Apple ships an iOS `PVAIDevice` guest kext.

---

## 4. Paravirtualized Scaler Accelerator (`AvpM2ScalerDevice` — `0x1a0b106b`)

### 4.1 Binary Protocol & ABI (`0x1001e3ed0..0x1001e41b8` & `IOSurfaceAccelerator` `0x1a7f42fc8`)

1. **Host Virtualization Wrapper (`AvpM2ScalerDevice`)**:
   - PCI Device `0x1a0b106b`, Class `0x120000`, **4 VirtQueues** (`w6=4` at `0x1002b0c08`).
   - Calls `IOSurfaceAcceleratorCreate(kCFAllocatorDefault, NULL, &accel)` during setup.
   - Disassembles incoming VQ request payloads:
     - **If `op == 1`** (`len == 0x20`): translates guest physical buffer pointer at `[buf + 0x08]` into a host VA stored at `[buf + 0x10]` via VM memory lookup (`0x1001e3f5c..0x1001e3f90`), calls `IOSurfaceAcceleratorParavirtProcessGuestData(accel, buf, 0x20)`, clears `[buf + 0x10]`, and returns `IOSurfaceAcceleratorParavirtProcessGuestData` result + updated payload to the guest.
     - **If `op == 2` (or extended `>= 0x610` / `>= 0xa10` request)**: invokes `IOSurfaceAcceleratorParavirtProcessGuestData(accel, buf, len)` (`0x1001e4124`), then checks if output copy-back is flagged and reads up to `8` `[gpa, len]` descriptors from the stack-unpacked request table (`[x24 - 0x340]` count `1..8`, `[x24 - 0x3c0]` GPA, `[x24 - 0x3b8]` length), maps each GPA -> HVA, and `memcpy`s the output buffers back into guest RAM (`0x1001e4138..0x1001e41b8`) before completing the VirtIO descriptor.

2. **Host Framework (`_IOSurfaceAcceleratorParavirtProcessGuestData` at `0x1a7f42fc8` in `IOSurfaceAccelerator.framework`)**:
   - Requires `len >= 8` and active `accel->connect` (`[x21, #0x24]`).
   - **Operation `1`**: requires `len >= 0x20`, non-NULL HVA `[buf+0x10]`, clamps size `[buf+0x18]` to `<= 0x298`, invokes `IOConnectCallMethod(..., selector = 0xb, ..., outputStruct = HVA)`, writes `kern_return_t` into `[buf + 0x04]`.
   - **Operation `2`**: requires `len >= 0x610`; zeroes `[buf+0x10..0x20]` if `[buf+0x10] != 0` and scratch fields `[buf+0x80..0xa8]`. If `len >= 0xa10`, checks attachment tag at `buf + len - 0x400`, calls `_applyGuestIOSurfaceBulkAttachmentKeys` on `srcSurfaceID` (`[buf+0x08]`) and `dstSurfaceID` (`[buf+0x0c]`), then invokes `IOConnectCallMethod(..., selector = 1, ...)` (`structSize = len - 0x460` or `len - 0x60`), writing `kern_return_t` into `[buf + 0x04]`.

### 4.2 Live Full-SIP Verification (`probe_scaler`)

Built and signed with **only** `com.apple.security.hypervisor = true` under Full SIP (`enabled`):

```text
=== probe_scaler2 (Full SIP, com.apple.security.hypervisor only) ===
createFn=0x1ba18e07c paravirtFn=0x1ba18efc8 xformFn=0x1ba18e4e4
IOSurfaceAcceleratorCreate -> 0x0 accel=0x100cb5250
IOSurfaceAcceleratorTransformSurface(64x64 -> 32x32) -> 0x0 (SUCCESS), dst[0]=0x42424242
IOSurfaceAcceleratorParavirtProcessGuestData(op=2, real IOSurfaceIDs) -> 0x0 (0), out_status=0x0
IOSurfaceAcceleratorParavirtProcessGuestData(op=1) -> 0x0 (0), out_status=0x0
exit=0
```

- Hardware 64x64 -> 32x32 `BGRA` surface scaling ran end-to-end on the Apple Silicon scaler block (`dst[0]=0x42424242`), and both paravirtualization paths (`op=1` and `op=2`) returned `KERN_SUCCESS` (`0x0`) with zero private entitlements!
- Stock `fw-27.2/kc.raw` already includes `com.apple.driver.AppleM2ScalerCSCDriver` (`265.0.0`), and mixed iPhone/iPad recipes (`27.2_24B119`) include `com.apple.driver.AppleM2ScalerParavirtDriver` (`IOSurfaceAcceleratorParavirtClient`, explicitly permitted in `VPhoneExecutable/VPhoneCommand/FirmwarePatcher/Kernel/CustomFirmwarePatches/Sandbox/KernelCustomFirmwarePatchParavirtUserClients.swift`).

### 4.3 Requests on a worker thread (2026-12-24)

`IOSurfaceAcceleratorParavirtProcessGuestData` returns only when the Mac's scaler has finished. It used to run in the doorbell write itself, so the vCPU that rang could run nothing else in the guest until then, and the guest counted that time as CPU time of the thread that rang.

An iPhone Duo guest uses the scaler for every frame of its closed screen. On the moving lock screen of a Duo on an M1, 36% of the samples of the VM process were in this call on vCPU threads. No request was seen from an iPhone guest unlocking and opening apps.

`vphone_hv_avp_scaler.m` now answers requests on a thread of its own, one after another. The doorbell only wakes it.

| Duo lock screen, % of one core, two starts each | in the doorbell | on the worker |
| --- | ---: | ---: |
| `backboardd` | 53 to 83 | 19 to 29 |
| all guest processes, `backboardd` alone busy | 72 to 99 | 36 to 45 |

- **Reset.** When the guest resets the device, the write returns after the request in progress is answered. The guest may reuse its memory from then on.
- **Saved states.** The worker takes part in the pause of the device workers and stops only with all four queues empty. Six states saved while the lock screen moved, and the last of them loaded, left the guest running with the same picture and load.

---

## 5. VirtualUSB: Kernel VHCI Entitlement Gate vs User-Space `0x1a01106b` & `0x1a06106b`

### 5.1 Hard Kernel Entitlement Proof (`AppleUSBUserHCI` in `host_kc.raw`)

Disassembling `AppleUSBUserHCIUserClient::start` inside macOS 27.3 `host_kc.raw` (`com.apple.driver.usb.AppleUSBUserHCI`, `0xfffffe000b42faa0..0xfffffe000b42fb08`) proves why `IOUSBHostControllerInterface` cannot run under Full SIP:

```asm
0xfffffe000b42faa0  mov    w0, #1                          ; CSR_ALLOW_UNTRUSTED_KEXTS
0xfffffe000b42faa4  bl     _csr_check
0xfffffe000b42faa8  cbnz   w0, 0xfffffe000b42fac0          ; If SIP ENABLED, skip root check!
0xfffffe000b42faac  ldr    x0, [x20, #0xe0]
0xfffffe000b42fab0  adrp/add x1, "root"                    ; 0xfffffe0007c64490
0xfffffe000b42fab8  bl     IOUserClient::clientHasPrivilege
0xfffffe000b42fabc  cbz    w0, 0xfffffe000b42fb08
0xfffffe000b42fac0  ldr    x0, [x20, #0xd8]
0xfffffe000b42fac4  adrp/add x21, "com.apple.developer.usb.host-controller-interface" ; 0xfffffe0007c64495
0xfffffe000b42fad0  bl     IOUserClient::copyClientEntitlement
0xfffffe000b42fad4  cbnz   x0, 0xfffffe000b42faec
0xfffffe000b42fad8  ldr    x0, [x20, #0xd8]
0xfffffe000b42fadc  adrp/add x1, "com.apple.usb.hostcontrollerinterface"              ; 0xfffffe0007c644c7
0xfffffe000b42fae4  bl     IOUserClient::copyClientEntitlement
0xfffffe000b42fae8  cbz    x0, 0xfffffe000b42fcf8          ; FAIL -> EACCES / kIOReturnNotPermitted
```

**Live Full-SIP Verification (`probe_usb`)**:

```text
=== probe_usb2 (Full SIP, com.apple.security.hypervisor only) ===
AppleUSBUserHCIResources service=0x90b
  IOServiceOpen(type=0) -> 0xe00002c7 ((iokit/common) unsupported function) conn=0x0
  IOServiceOpen(type=1) -> 0xe00002c7 ((iokit/common) unsupported function) conn=0x0
  IOServiceOpen(type=2) -> 0xe00002c7 ((iokit/common) unsupported function) conn=0x0
  IOServiceOpen(type=3) -> 0xe00002c7 ((iokit/common) unsupported function) conn=0x0
  IOServiceOpen(type=4) -> 0xe00002c7 ((iokit/common) unsupported function) conn=0x0
  IOServiceOpen(type=5) -> 0xe00002c7 ((iokit/common) unsupported function) conn=0x0
IOUSBHostControllerInterface -> 0x0 err=Error Domain=IOUSBHostErrorDomain Code=-536870195 "Failed to create IOUSBHostControllerInterface." UserInfo={NSLocalizedRecoverySuggestion=, NSLocalizedDescription=Failed to create IOUSBHostControllerInterface., NSLocalizedFailureReason=Unable to connect to the kernel.}
exit=0
```

Even `sudo` root processes fail this check under Full SIP unless signed with Apple's restricted `com.apple.developer.usb.host-controller-interface` or private `com.apple.usb.hostcontrollerinterface` entitlement.

### 5.2 Why `vphone-hv` Bypasses Kernel VHCI Cleanly in User Space

Guest firmware already contains native VirtIO-USB **and** PCIe xHCI stacks inside `vresearch101`:

1. **Guest USB Device Mode (`AvpVirtioUsbControllerDevice` — `0x1a01106b`, PCI class `0x0c03fe`, 4 VQs)**:
   - Used across **all three boot stages**:
     - `OpenAVB.bin` DFU ([openavb_boot_rom.md](../Firmware/openavb_boot_rom.md)): enumerates Apple DFU (`VID 0x05ac`, `PID 0x1227`), accepts OpenAVB stage-0 `0x41 0x70..0x72` vendor identity uploads + LZFSE iBSS, and disables `+0x404`/`+0x400` before iBSS handoff.
     - `iBSS` / `iBEC` Recovery: initializes the same `0x1a01106b` VirtIO-USB device controller (`Recovery` PIDs `0x1280..0x1283`).
     - Booted iOS/iPadOS/watchOS/tvOS (`kc.raw` contains `AppleVirtIOUSBDeviceController`, `AppleVirtIOUSBConfiguration`, `AppleVirtIOUSBCompletionQueue`, `AppleUSBDeviceMux`, `AppleUSBDeviceNCM`). Guest `fw/dt.txt` exposes:
       - `arm-io/usb-device`: `configuration-string = "muxNcm"`, `ncm-control-ecid-mac = 1`, `ncm-interrupt-ep-disabled = 1`, `product-string = "PCC Research Environment Virtual Machine"`, `vendor-id = 0x5ac`.
       - `port-virtual-1`: `device_type = "port-virtual"`, `port-type = 1`, `transports-supported = 2`.
2. **Guest USB Host Mode (`XhciHostController` — `0x1a06106b`, PCI class `0x0c0330`)**:
   - Stock `fw-27.2/kc.raw` includes `com.apple.driver.usb.AppleUSBXHCI`, `AppleUSBXHCIPCI`, `AppleEmbeddedUSBXHCIPCI`, `AppleSynopsysUSBXHCI`, and `AppleUSBHostiOSDevice`.
   - `vphone-hv` can emulate an xHCI MMIO BAR on `00:09.0` (`0x0c0330`) in user space to attach virtual HID touchscreens/keyboards, or bridge external physical USB dongles using `VPhoneExecutable/VPhoneVirtualization/UI/HostDevices/VPhoneIOUSBHostTransport.swift` (`IOUSBHostDevice` + `IOUSBHostInterface`, which requires **no** VHCI entitlement!).

### 5.3 Full-SIP User-Space USB Architecture (`--dfu`, `VPhoneRestore`, and `usbmuxd`)

Instead of injecting virtual USB devices back into the macOS host kernel (via `IOUSBHostControllerInterface`) only for user-space tools (`MobileRecoveryCore`, `usbmuxd`, `ideviceinstaller`) to open them via IOKit:

```text
Guest (OpenAVB / iBSS / iBEC / AppleVirtIOUSBDeviceController + AppleUSBDeviceMux)
   │  VirtIO-PCI 0x1a01106b (BAR0 VirtIO cfg/doorbells, 4 VQs, +0x400/+0x404 enable regs)
   ▼
vphone-hv User-Space USB Controller Emulation (Full SIP, zero VHCI)
   ├── [DFU / Recovery Pipe] ──► Unix Socket / Pipe (--usb-sock)
   │      └── MobileRecoveryCore/libirecovery.c virtual backend:
   │          direct EP0 SETUP/IN/OUT + Bulk IN/OUT to dfu.c / openavb.c / recovery.c
   │          => `vphone-cli vm launch --dfu`, `vm create`, `vphone-cli restore` work under Full SIP!
   └── [Booted "muxNcm" Pipes] ─► User-Space AppleUSBDeviceMux + usbmuxd UNIX Socket
          └── Exports `USBMUXD_SOCKET_ADDRESS=/path/to/usbmuxd.sock` (plist/TCP mux)
             => `ideviceinstaller -u <UDID> install <ipa>`, `iproxy`, `idevicedebug` work under Full SIP!
```

1. **In-Process `VPhoneRestore` Integration**: `VPhoneExecutable/VPhoneCommand/VPhoneRestore/MobileRecoveryCore/libirecovery.c` already abstracts `irecv_usb_control_transfer`, `irecv_usb_bulk_transfer`, and `irecv_get_string_descriptor_ascii` across `IOKit` vs `libusb`. Adding a third `VPHONE_USB_SOCKET` backend (~150 C LOC forwarding control/bulk transfers to `vphone-hv`'s `0x1a01106b` virtual controller socket) makes `--dfu` and `vphone-cli restore` (`MobileRestoreCore/Recovery/{dfu.c,openavb.c,recovery.c}` and `VPhoneExecutable/VPhoneCommand/VPhoneRestore/VPhoneRestore/Recovery/VPhoneRecoveryProbe.swift`) work identically under Full SIP without `AppleUSBUserHCI`.
2. **USB Multiplexer (`usbmuxd`) Bridge for App Install-Gate Testing**: Once iOS boots `AppleUSBDeviceMux`, `vphone-hv` acts as the USB host controller on `0x1a01106b`: selects configuration `"muxNcm"`, claims the bulk IN/OUT USB-Mux endpoints, exchanges the `AppleUSBDeviceMux` link header + TCP/IP packets, and exposes a local `usbmuxd`-compatible UNIX domain socket (`USBMUXD_SOCKET_ADDRESS`). That restores genuine `installd` testing via `ideviceinstaller` without touching `/var/run/usbmuxd` or requiring any USB entitlement. It also answers `SavePairRecord`, `ReadPairRecord` and `DeletePairRecord`: libimobiledevice keeps no copy of its own, so without them every lockdown session ends in "Invalid configuration" right after a successful pairing. Records are plists named after the UDID in `<machine>/PairRecords` (`vphone_hv_usb_pair.c`), so they outlive the process and are deleted with the machine. They contain private keys that every copy of the guest's disk trusts, so a record is 0600 in a folder that is otherwise 0777 (`VPhoneHostFilePermissions` leaves it alone), the socket answers these three requests only for the same user and root, and clones, templates and exports leave `PairRecords` out: a copy asks for Trust again. When the guest has forgotten a pairing whose record is still there, for example after restoring an older snapshot, tools fail with "Invalid HostID"; `idevicepair pair` replaces the record.

### 5.4 Attaching the guest to macOS over USB/IP

Finder, Xcode and CoreDevice only see devices in the Mac's own USB tree, so §5.3 does not serve them. `vphone-hv` cannot create a kernel USB device itself (§5.1), but a program whose signature carries `com.apple.developer.usb.host-controller-interface` can. [usbip-macos](https://github.com/karstx/usbip-macos) 0.1.0 is such a program, notarized, with an entitlement Apple granted to its author. It is a USB/IP client, so `vphone-hv` is the USB/IP server:

- `VPhoneHypervisor/vphone_hv_usb_ip.c`: the protocol, without threads, locks or sockets.
- `VPhoneHypervisor/vphone_hv_usb_export.c`: the listener, one thread per endpoint, and taking the device from the machine's usbmuxd and giving it back.
- `make test-usb-ip` in `VPhoneHypervisor` runs both against a fake guest.

What the server has to respect:

- **One transfer per endpoint.** `AppleVirtIOUSBDeviceController` panics ("not implemented") on a second one. The client keeps up to 8 open per bulk endpoint, so the server queues them. For the same reason the machine's usbmuxd and the client cannot share the device.
- **Two connections.** The client lists the devices on one connection and imports on a second. The listener closes only after an import.
- **Cancelling.** A waiting read can be taken back at any time. A write may be half taken by the guest, so it gets a second to finish.
- **No re-enumeration.** USB/IP cannot announce that a device changed. A physical iPhone changes its descriptors after vendor request `0x52`. This guest does not: its device tree sets `configuration-string = "muxNcm"`. iOS 27.0.1 with the cloudOS 26.4 device tree answered `0x45` with `01 01 01 00` and offered usbmux and two NCM pairs before any `0x52`, accepted mode 3 without a change, and stalled mode 5. Guests older than that are not tested.

Measured on macOS 27.2 with Xcode 27.1 and an iOS 27.0.1 guest, SIP off on that Mac: the guest appears under `AppleUSBUserHCI`, and the Mac's usbmuxd lists it. CoreDevice's tunnel uses the second NCM pair (interfaces 3 and 4, endpoints `0x03`/`0x83`). The largest transfer was 32768 bytes. With SIP fully on it is not tested; by §5.1 the entitlement is what the kernel checks in that case.

---

## 6. Non-iOS Apple OS Families on `vphone-hv` (`iPadOS`, `tvOS`, `HomePod`, `HomeView`, `watchOS`, `visionOS`)

Analysis of `VPhoneKit/VPhoneCoreKit/VirtualMachine/VPhoneGuestDevice.swift`, `VPhoneExecutable/VPhoneCommand/FirmwarePatcher/DeviceTree/DeviceTreeGuestDevicePatches.swift`, `VPhoneKit/VPhoneCoreKit/Firmware/VPhoneResources.swift`, `VPhoneExecutable/VPhoneVirtualization/UI/VirtualMachine/VPhoneVirtualMachine.swift`, `VPhoneExecutable/VPhoneVirtualization/UI/UserInterface/VPhoneApplication.swift`, and `VPhoneExecutable/VPhoneVirtualization/UI/UserInterface/VPhoneVirtualMachineKeySender.swift` shows that **all non-iOS guests boot on the exact same `vresearch101ap`/`vphone600ap` ROM, SEP, and PCI/MMIO hardware contract** that `vphone-hv` already emulates.

### 6.1 Guest Family Technical Matrix

| OS Family (`VPhoneGuestDevice.Family`) | Known Devices / Boards | Screen Config (px / ppi / scale) | Userland Arch & DSC Location | Kernel / Restore Differences | DeviceTree / Audio / HID Differences | `vphone-hv` Readiness |
| --- | --- | --- | --- | --- | --- | --- |
| **iPadOS** (`.iPad`) | `iPad16,1` (`j410ap`), `iPad15,7` (`j481ap`), `iPad15,3`/`15,5`, `iPad16,3`/`16,5`, `iPad17,1`/`17,3` | e.g. `1488x2266@326` (2x), up to `2064x2752@264` (2x) | `arm64e`; `System/Cryptexes/OS/System/Library/Caches/com.apple.dyld` | Separate `RestoreDeviceTree` (`iPhone99,11`) vs installed board DT | `iPadProduct`/`Artwork`/`Identity` DT copy; phone-only keys removed (`island-notch-location`, `ui-reachability`, `watch-companion`, ringer switch); `supports-driverkit=1` for USB touch; `Esc` passes as key (not back swipe) | **Already verified live** on Full-SIP `vphone-hv` (iPadOS 27.0.1 `SpringBoard`) |
| **tvOS** (`.appleTV`, `usesTVOS`) | `AppleTV5,3` (`j42dap`), `AppleTV14,1` (`j255ap`), `AppleTV18,1` (`j265ap`) | `1920x1080@72` (1x, HD) / `3840x2160@144` (2x, 4K) | **HD (`AppleTV5,3`) = plain `arm64`**, no PV GPU driver; 4K = `arm64e` (OTA over HD base). Monolithic `System/Library/Caches/com.apple.dyld` | No VirtIO balloon (`!options.usesTVOS`). Requires TV TPRO dyld + kernel pager patches; 27.2 disables `TVSetupV2`/`TVSetupV2HW` (`CustomFirmwareTVSetup.swift`) so keyboard remote works | `app-macho-architecture` copied from donor; `vphoned-tvos`; `Esc` (`0x35`) forwarded as native keyboard Back/Menu (`sendTVBack()`); Mac `Home` (`0x73`) sends `0x0C/0x40` down/up; Control Center = 1.2s hold `0x0C/0x40`; `syncsGuestEnvironment = false` | **Ready** — note `vphone-hv`'s `vphone_hv_shadow.c` **already includes the EL0 plain-`arm64` No-PAC trampoline** required by `AppleTV5,3`! |
| **HomePod Software** (`.homePod`, `usesTVOS`) | `AudioAccessory5,1` (`b520ap`, HomePod mini) | `320x320@72` (1x dummy canvas) | `arm64e` dyld/launchd (even 27.0); Monolithic DSC | Custom `homepod_26.5_23L471` kernelcache recipe (`sources: b520_26.5 + base + vphone600_26.4`, overrides for AMFI/corecrypto/AppleImage4/IOTimeSync). No VirtIO balloon | `horseman`, `siri-hub`, `app-macho-architecture` copied; `/product/product-id` stays virtual (`20B` token untouched to preserve LED/brightness path); `VirtualAudio` uses `ProductIDOverride = 4`; `/product/cryptex1-product-class = 0xf4`; `vphoned-tvos`; guest audio via `virtio-snd` | **Ready** — `vphone-hv` already implements `PGDevice` display canvas (`--width 320 --height 320`) + `virtio-snd` (`vphone_hv_pci.c`) |
| **HomeView Software** (`.homeView`, `usesTVOS`) | `HomeAccessory17,1` (`j490ap`), `HomeAccessory17,2` (`j491ap`) | `1088x1088@264` (2x square) | `arm64e`; Monolithic DSC (`usesTVOS`) | 27.2 OTA over `AppleTV5,3`; 27.3 IPSW native; disables `BreadBoard.plist` `widgetSmartStacks`. No VirtIO balloon | `app-macho-architecture` (`idiom == "home"`) copied; sets `/product/supports-driverkit = 1` for USB touch + `driverkitd`; `vphoned-tvos` | **Ready** — standard `vphone-hv` PG + input (`1088x1088`) |
| **watchOS** (`.watch`) | `Watch7,18` (`n227bap`, Series 11 46mm) | `416x496@326` (2x) | `arm64_32` / `arm64e` userland; Monolithic DSC | Custom `watch_26.4` / `watch_27.2_24S116` kernelcache recipe (mixes watchOS kexts `watch7c_*` + `base` + `vphone600_26.4`). No VirtIO balloon (`!options.isWatchGuest`). Watch audio HAL `VPhoneVirtIOSound` repatched (`MachOBuildPlatform.watchOS`) + `VirtualAudio` speaker gates (`VPhoneExecutable/VPhoneCommand/FirmwarePatcher/CryptexFilesystem/CryptexFilesystemPatcherWatchAudio.swift`) | Copies `artwork-display-gamut`, `artwork-dynamic-displaymode`, `framebuffer-identifier`; rewrites `vphone600-gestalt-variants/d47vm2025vre-variant` (`tag-ards`, `tag-arsf`, etc.) to prevent `"unsupported screen class"`; sets `/product/supports-driverkit = 1` for USB touch; `vphoned-watchos`; Side Button = HID `0x0C/0x95` (Help), Crown = `0x0C/0x40` (Home), Power = `0x0C/0x30` | **Needs verification of `arm64_32` EL0 32-bit compatibility** in `vphone-hv` (`SCTLR_EL1` / `PSTATE.nRW` = `0`, 64-bit `arm64_32` ILP32 runs in AArch64 `EL0` cleanly via `vphone_hv_shadow.c` — just confirm no 33-bit pointer truncation assumptions in shadow/trap handlers) + `0x0C/0x95` button helper |
| **visionOS** (`.vision`) | `RealityDevice14,1` (`n301ap`, Vision Pro research) | `1280x720@72` (1x bring-up canvas) | `arm64e`; Monolithic DSC (`family == .vision`) | `visionos` preset keeps services/template un-slimmed; excludes VirtIO balloon (`!options.isVisionOSGuest`); patches `wakeboardd` `_rt_v201_display_vsync_dequeue` `fcvtps -> fcvtzs` (`VPhoneExecutable/VPhoneCommand/FirmwarePatcher/CustomFirmware/ExecutablePatches/CustomFirmwareVisionOSFramePacing.swift`) | Standard `vphone600` virtual display hosts desktop via `WBDisplayTap` / `PGDisplay`; no host camera (`!options.isVisionOSGuest`); immersion control via `vphoned-visionos` (`VPhoneVisionOSImmersionModel.swift`) | **Ready** — reuses `vphone-hv` `PGDevice` `1280x720`, audio, `vsock` (`vphoned-visionos`), and input |

### 6.2 Key Hardware/Platform Takeaways for `vphone-hv`

1. **Zero Boot-ROM or SEP Divergence**: Every family above boots `OpenAVB.bin` + `OpenSEP.bin` + `vresearch101` `SPTM`/`TXM`/kernelcache, passing the personalized board `DeviceTree.<board>.im4p` (plus `DeviceTreeGuestDevicePatches` edits) via the normal `vphone-hv` DeviceTree loader.
2. **No-PAC `arm64` & `arm64_32` Compatibility**: `vphone-hv` already implements the split EL1/GL1-PAC vs EL0 No-PAC trampoline for plain `arm64` (`AppleTV5,3`). Because `arm64_32` (`Watch7,18`) executes as AArch64 ILP32 (not AArch32 `PSTATE.nRW`), hardware trap-and-emulate + `vphone_hv_shadow.c` translate page attributes natively as long as `TCR_EL1`/`TTBR0_EL1` preserve AArch64 EL0 execution.
3. **Host-Side UI / HID Differences**: Adding `--guest-family` (or reading `config.plist`) in `vphone_hv_main.c` / `vphone-cli` handles all family quirks cleanly:
   - Pass guest `--width`, `--height`, and `--ppi` from `VPhoneGuestDevice.screen` (`416x496@326` Watch, `1088x1088@264` HomeView, `320x320@72` HomePod, `1920x1080`/`3840x2160` Apple TV, `1280x720@72` Vision Pro).
   - Route Watch Side Button (`0x0C/0x95`) and tvOS `Esc`/`Menu`/`Home` long-press through `vphoned` VSOCK (`1339`) or `VirtIO-input` keyboard/consumer HID device.
   - Only attach VirtIO memory balloon on iOS/iPadOS (explicitly excluded on `tvOS`, `HomePod`, `HomeView`, `watchOS`, and `visionOS` in `VPhoneExecutable/VPhoneVirtualization/UI/VirtualMachine/VPhoneVirtualMachine.swift`).
