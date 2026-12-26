# iPhone product type

## Symptom (2026-12-25)

On an iPhone 16 guest (iPhone17,3, iOS 26.6.2 23G90) the Phone keypad had
67-point keys that touched each other, high on the screen. A real iPhone 16
has 78-point keys 12 points apart.

## MobileGestalt's product type

libMobileGestalt (`device_map.c`) reads `IODeviceTree:/product` `product-id`
once, in a `dispatch_once`. Anything but 20 bytes is logged as
`invalid product id '%@'`. It looks the 20 bytes up in its product table, 523
records of 32 bytes `{identifier[20], flags, type, 0}` in `__TEXT,__const`
(flags 1 marks a virtual product), and keeps the index of the record it finds.
`MGGetProductType()` returns that record's type; `MGIsDeviceOfType()` compares
the 20 bytes.

| Product-id | Record | Flags | Type |
| --- | --- | --- | --- |
| The research VM's (`513d7710…`), which an iPhone guest keeps | 485 | 1 | `0xe474c033` |
| D47AP's (`1c2775a0…`), from `DeviceTree.d47ap.im4p` in `FirmwareOriginals` | 55 | 0 | `0x32bfe8d5` |

The record index and the global that holds the product-id were read from a
live guest process; the whole table was dumped from it.
`+[TPUIConfiguration screenSize]` in TelephonyUI compares `MGGetProductType()`
with `0x32bfe8d5` among others. The VM's type matches none, and TelephonyUI and
CallsDialer take their smallest layout.

## The iPhone's type in one process

A probe that loads TelephonyUI and CallsDialer printed their layout values with
and without `MGGetProductType()` forced to `0x32bfe8d5` (lldb, `x0` written at
its returns). 25 values changed, among them:

| Value | VM's type | iPhone 16's type |
| --- | --- | --- |
| `-[UIScreen screenSizeCategory]` | 0 | 5 |
| `requiresSmallScreenConfig` | 1 | 0 |
| `+[PHUIConfiguration screenSize]`, `+[TPUIConfiguration screenSize]` | 0 | 12 |
| `handsetDialerSpacing` / `handsetDialerSize` | 0 / 2 | 5 / 4 |
| `inCallControlSpacing` / `inCallControlSize` | 0 / 2 | 5 / 4 |
| `PHHandsetDialerNumberPadButton` padding / diameter | 0 / 67 | 12 / 78 |
| `TPNumberPadButton` padding / diameter | 0 / 75 | 12 / 78 |

MobilePhone started under debugserver with the same override drew the real
iPhone 16 keypad.

## D47AP's product-id in the device tree (2026-12-25)

This is what `preboot-cfw-devicetree_foldable_product_id` does for the iPhone
Duo. Tested by replacing the 20 bytes in the machine's
`hv-fw/devicetree.img4`, which `vphone-hv` boots from (the guest's Preboot was
left alone; `cfw install` stages `hv-fw` from it again). The guest rebooted in
a loop, about 28 s per cycle:

- backboardd aborted in QuartzCore `sil_mgr_instance` ("CoreAnimation: Failed
  to create SILManager, aborting..."), called from
  `CA::WindowServer::IOMFBDisplay::update_secure_indicators`. launchd logged
  `rebooting due to critical process crashes: backboardd` and
  `Rebooting to device recovery environment`.
- SpringBoard raised in `-[CASecureIndicatorLayer _copyRenderLayer:layerFlags:commitFlags:]`,
  the crash the Duo's fold guard swallows.
- nearbyd failed an assertion. It has no crash report from before the test.

The iPhone's identity turns on its secure indicator light, which the VM's
framebuffer cannot drive. `sil_mgr_instance`, `update_secure_indicators` and
the `CASecureIndicatorLayer` method call no MobileGestalt function themselves
(their calls resolved from a live QuartzCore: SILManager, IOMobileFramebuffer,
libc++, os_log); what chooses the path was not found. Restoring the original
`devicetree.img4` brought the guest back.

## libvphoneproducttype (2026-12-25)

`system-apps-cfw-product_type` changes the answer, not the identity.
`libvphoneproducttype.dylib` detours `MGGetProductType` with MISFixDetour and
answers the type in `/usr/lib/libvphoneproducttype.plist`. `cfw install`
writes that file: it reads the iPhone's product-id from the board tree in
`FirmwareOriginals` and its type from MobileGestalt's table in the guest's own
shared cache (the table `preboot-exp-visionos_virtual_product` reads). The
product-id, `MGIsDeviceOfType`, the virtual flag and every other answer stay the
VM's.

SystemHook loads the dylib into the apps attitude simulation serves (`.app`
executables outside `/System/Library/` that are not SpringBoard), and into
SpringBoard and backboardd; see the next section for the last two.

Checked on the 26.6.2 guest, first with the dylib, its plist and the new
SystemHook copied into `/usr/lib`, then after `cfw update-environment` from a
bundle with this patch had written them (`apps are told product type
0x32bfe8d5`):

- `vphone-systemhook.log` shows `product-type=… result=loaded` for MobilePhone,
  InCallService and its extension, Spotlight and WidgetRenderer.
- The Phone keypad matches the debugger run: larger keys with gaps, lower on
  the screen.

| Before (the VM's type) | After (`0x32bfe8d5` in MobilePhone) |
| --- | --- |
| ![Phone keypad before](Evidence/phone_keypad_product_type_before_20261225.png) | ![Phone keypad after](Evidence/phone_keypad_product_type_after_20261225.png) |

- Settings, Camera, Safari, Calculator and Clock started and left no crash
  report. App Store showed "Cannot Connect" both with the plist and with it
  moved away.

## SpringBoard and backboardd (2026-12-25)

Whether they could take the type depended on whether the secure indicator path
follows `MGGetProductType`. One boot with a SystemHook that also loads the
dylib into both:

- `libmisfix.log` has `detour: MGGetProductType … in libMobileGestalt.dylib`
  and `product type: MGGetProductType answers 0x32bfe8d5` for SpringBoard and
  backboardd, at the same address as in the apps of that boot.
- No crash report and no `critical process crashes` over the boot, also with
  Camera open and its capture session started.
- The home screen and Control Center looked the same as with the VM's type.

So the indicator path follows the product-id or another MobileGestalt answer,
which stay the VM's, and both processes take the iPhone's type.

Camera rotated its onboarding sheets and zoom labels a quarter turn in that boot
and also after rebooting with the hook out of SpringBoard and backboardd:
the accelerometer provider holds a 90° pose (`display.rotation` reports the
interface at 0° and the accelerometer at 90°), which Camera follows.

## Open

- iPad guests keep the VM's product-id as well and were not checked.
