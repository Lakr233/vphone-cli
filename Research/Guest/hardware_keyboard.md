# The guest's hardware keyboard under vphone-hv

How the Mac keyboard reaches the guest since 3.0, why it did not until this
was written, and what was measured. Measured on an iPhone17,2 guest with
iOS 26.5 unless said otherwise. The 2.x path through Virtualization.framework
is in [keyboard_event_pipeline.md](keyboard_event_pipeline.md).

## The path

```
NSEvent -> VPhoneApplication.takeKeyEvent   menu shortcuts, Esc, fn/globe, keys sent through vphoned
        -> VPhoneVirtualMachineView         VPhoneGuestKeyboard: presses, releases, what is held
        -> vphone-hv, VirtIO input 00:06.0  EV_KEY + SYN_REPORT
        -> AppleVirtIOInputKeyboard         8-byte boot report on an IOHIDInterface (kernel)
        -> vphoned (vphoned_keyboard.m)     reads each report, hands it on unchanged
        -> IOHIDUserDevice "vphone keyboard"
        -> AppleUserHIDEventDriver -> backboardd
```

## Why every key was lost in 3.0 to 3.2.2

2.x attached `VZUSBKeyboardConfiguration`, a USB keyboard. vphone-hv attaches a
VirtIO input device in its place. In the guest, `AppleVirtIOInputKeyboard`
starts on it and publishes an `IOHIDInterface` (Generic Desktop, Keyboard), but
no event driver starts on that interface, so nothing reads it.

The rule that starts iOS's keyboard driver is "HID Keyboard Driver" in the
`Info.plist` of `com.apple.AppleUserHIDDrivers`:

```
IOProviderClass     IOHIDInterface
DeviceUsagePairs    1/6, 1/7, 1/8, 1/128
HIDDefaultBehavior  ""
```

IOHIDFamily's property matching rejects a provider without a
`HIDDefaultBehavior` property when the rule has that key. USB HID devices get
the property from their own rules, and `IOHIDUserDevice` sets it itself.
`AppleVirtIOInputKeyboard` sets neither it nor a product ID. The touch device is
not affected: it reports as a mouse, and the rule for usage 1/2 has no such key.

`device.input_devices` shows it: seven services on 3.2.2, "VirtIO Multi-Touch"
among them, and no keyboard.

## Ways to fix it

| Way | Result |
| --- | --- |
| The host gives the device what iOS matches on | Not possible. The rules "AppleDFR V1" and "V2" take a HID interface by vendor 1452 and product 34304 or 33538 alone, but the driver has a fixed vendor ID (1452), publishes no product ID on the interface, and copies none of the name, serial number and IDs in the VirtIO config there. |
| The host emulates a USB controller with a USB keyboard | Would work as in 2.x, and needs an xHCI emulation vphone-hv does not have. |
| A kernel or `Info.plist` patch in a patch set | Reaches only guests patched again, and has to be found again for each iOS version. |
| Add a matching rule in the running guest (`IOCatalogueSendData`) | Works, and can bring the guest down. The rule must carry `IOUserServerCDHash` and `kOSBundleDextUniqueIdentifier` of the driver. With both, two boots of two worked. Without them the kernel panicked in two boots of two: data abort at address 0xc, a few seconds after the call. |
| vphoned reads the reports and republishes them | Taken. Only IOKit user clients, the same way as the "vphone touchscreen" that vphoned has registered since 3.0, and it reaches existing guests with the next vphoned. |

vphoned leaves the guest alone when the VM has no VirtIO keyboard, and when iOS
does run an event driver on it. It tries to open the VirtIO keyboard ten times,
a second apart, and logs one line, `vphoned: keyboard: ...`.

## The on-screen keyboard

iOS hides its on-screen keyboard while a hardware keyboard is attached. 2.x
attached one at every start, so the on-screen keyboard was hidden from the
start; 3.0 to 3.2.2 had none, so it always showed. vphoned registers its
keyboard with the first key typed on the Mac, not at start: who uses the guest
by touch keeps the on-screen keyboard. A modifier alone does not count, since
Command may be the start of a Mac shortcut. The first key and those after it
wait until the event system has opened the keyboard (`DeviceOpenedByEventSystem`
on the `IOHIDUserDevice`), at most three seconds.

From the first key on, the on-screen keyboard is hidden as in 2.x. Device >
Input > Toggle Software Keyboard brings it back while the hardware keyboard stays.
With Device > Input > Use Hardware Keyboard off, vphone-hv attaches no VirtIO keyboard
(`disable_keyboard`), and the guest never gets one.

## Keys that stay down

The guest repeats a held key by itself, so a lost release types forever. On the
Mac:

- `NSApplication` drops the key-up of a key let go while Command is down.
  `VPhoneApplication` hands key-ups to the view directly.
- The window with the focus gets the releases. When the VM window loses it, it
  releases every key it holds, through the VirtIO keyboard and through vphoned.
- A menu shortcut that opens a window leaves its key-up there. The key is
  forgotten at its next press instead of swallowing that press's release.
- Left and right modifiers are told apart by the device bits of
  `modifierFlags`. The family flag stays set while the other one is down.

Caps Lock is one flags change for each press on the Mac. iOS ignores a press
of 60 ms, so it is held for 200 ms.

## Keys and layouts

The keyboard carries key positions, not characters, so the guest's own layout
decides what a key types (Settings, General, Keyboard, Hardware Keyboard).
`AppleVirtIOInputKeyboard` hands on neither the § key of an ISO keyboard
(`KEY_102ND`, iOS 26.5) nor Forward Delete (`KEY_DELETE`, iOS 26.5 and 27.3).
vphoned sends both, along with the keys listed in
[keyboard_event_pipeline.md](keyboard_event_pipeline.md).

The Edit menu's Select All takes Command-A even while nothing answers it, so the
VM view does, and sends it through vphoned like Copy and Paste.

