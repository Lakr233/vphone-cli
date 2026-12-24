[tvOS support](../tvos_support.md)

# Apple TV 4K: OTA and tvOS 27

## Apple TV 4K from its OTA

Apple publishes no IPSW for any Apple TV 4K. The full tvOS 26.6 (23L773) OTA
for AppleTV14,1 (J255, A15) is a 4.76 GB AEA archive whose key AppleDB records.
Its userland is arm64e and, like the HD's, monolithic: no cryptexes. It ships
the IOGPU Metal stack, and every import of the paravirtual GPU driver resolves
in its shared cache. The OTA has no root filesystem image, only 37
`payloadv2/payload.NNN` chunks, each a `pbzx`-compressed Apple Archive with
owners, modes, BSD flags and APFS compression per entry, plus the root
filesystem's `.mtree` (an IM4P `msys` around a `pbze`/LZFSE Apple Archive
manifest), `.root_hash` and `.trustcache`, and the J255 device tree.

An Apple TV 4K guest is the Apple TV HD's 26.6 IPSW (same build) restored with
the J255 identity, its userland swapped for the OTA's in `cfw install`.

### Creating one

```zsh
vphone-launchpad-cli vm create tv4k --device AppleTV14,1 --cpu 4 --memory 4096 --disk-size 48
```

or `vphone-cli vm create tv4k --device AppleTV14,1`, or in Launchpad New
Machine > Device > Apple TV 4K (3rd generation). The firmware catalog pairs the
4K with the HD's 26.6 IPSW and cloudOS 26.4, and lists the OTA's URL, length
and key; `fw prepare` downloads the OTA into `<ipsw cache>/ota/` under
`AppleTV14,1_26.6_23L773_OTA.aea`, or uses the copy already there. The machine
gets the `tvos-4k` preset. Step by step, with local files:

```zsh
"$cli" vm new tv4k --cpu 4 --memory 4096 --disk-size 48
"$cli" fw set-patches tv4k --preset tvos-4k
"$cli" fw prepare tv4k --device AppleTV14,1 \
  --iphone-source "$hd_266_ipsw" --cloudos-source "$cloud_ipsw" \
  --ota-source ~/.vphone/ipsws/ota/AppleTV14,1_26.6_23L773_OTA.aea
"$cli" fw patch tv4k
```

then DFU, `restore`, `cfw install` and launch as for the HD. `--ota-key
<base64>` gives the key for an OTA the catalog does not list; a local OTA of a
listed build takes the catalog's key.

### What `fw prepare` does

`fw prepare --device AppleTV14,1` resolves the IPSW as the HD's
(`VPhoneGuestDevice.restoreBase`), so the restore tree is
`iPhoneOS_AppleTV5,3_26.6_23L773_Restore` and the hybrid manifest is built
from the HD's identity, as for an HD guest. Then, with
`VPhoneOTAArchive` (`VPhoneKit/VPhoneArchiveKit/Transfer`):

1. Before any IPSW is unpacked, the OTA is decrypted far enough to read
   `AssetData/boot/BuildManifest.plist`: it must list AppleTV14,1 and be the
   IPSW's build. A wrong key fails here too.
2. After the restore tree is built, one pass over the OTA writes
   `AssetData/boot/Firmware/all_flash/DeviceTree.j255ap.im4p` into the
   tree's `Firmware/all_flash`, beside J42d's, and every
   `AssetData/payloadv2/payload.NNN` plus `payload_chunks.txt` into
   `<vm>/OTAUserland`. The `.ecc` files, firmware, kernel and BOMs are skipped.
   The chunks must be numbered from 0 and match the list one for one. The
   folder is assembled under a temporary name and renamed into place; a
   prepare for any other firmware removes a stale one.
3. `config.plist` records AppleTV14,1 and its 3840x2160 @2x screen. The
   paravirtual GPU driver and compiler plugin are staged into `.pcc-gpu` as for
   an iPhone: only a plain-arm64 guest skips them.

The reader uses the system AppleArchive framework (`libAppleArchive`), no
`ipsw`, `aea` or `aa` process. `ArchiveEncryptionContext` reads the AEA
header and takes the symmetric key; `ArchiveByteStream.decryptionStream`
returns nil for a wrong key. The decrypted archive is segmented: its top-level
entries are metadata (`TYP=M`), and each `YOP=E` (extract) entry's `DAT` blob
is another, uncompressed Apple Archive with the next run of files; `YOP=M` is
the segment manifest and `YOP=O` the owner and mode fix-ups. Each segment is
decoded from its parent's blob through a custom byte stream, and members stream
to disk in 8 MiB blocks, so the 4.76 GB OTA is read once and never held in
memory: the pass over the real OTA takes about a second. A decrypted archive
(`AA01`, or `pbz*` compressed) reads the same way without a key.
AppleArchive's Swift wrappers close their stream when released and a decoder
does not retain its input, so every layer is kept alive until the read ends;
without that the first header read fails with `ioError`.

`fw patch` keeps the recorded AppleTV14,1 although the HD manifest does not
list it, and `cfw install` takes the guest's own board tree when J42d's is
there too.

### What `cfw install` does

`system-tv-exp-ota_userland` empties the System volume and runs `/usr/bin/aa
extract` for each chunk as root, before every other guest step, then records
the chunk list on the volume so an environment update does not extract it
again. The GPU driver and compiler plugin get `LC_BUILD_VERSION` platform tvOS
(`MachOBuildPlatform`), an Apple ad-hoc re-sign and a resealed bundle; AMFI's
trust-cache check is already patched to accept any cdhash, so the HD's static
trust cache does not matter.

The `tvos-4k` preset is `tvos` with the GPU bundle and
`system-tv-exp-ota_userland` on and both TV TPRO patches off: arm64e dyld
handles hardware TPRO, and those patches are for plain-arm64 dyld only. The
installer admits the GPU bundle and the userland swap only for an arm64e TV
guest (`FirmwareGuestPatchResolution.tvArm64eGuestPatches`).

### Results

Prototype, 2026-10-15 (VM `tvtest-4k`, staged by hand with `ipsw`): the guest
boots to the tvOS home screen. vphoned answers with `model` AppleTV14,1, tvOS
26.6, a 1920x1080-point screen at 2x; screenshots are 3840x2160. Control
Center's platters and the dock shelf render as materials. On the host the VM
has five `ParavirtualizedGraphicsGPUTask` processes (each HD guest has two),
and one had used 4.5 s of GPU time while every HD guest task read 0: the guest
renders through the paravirtual GPU. Settings > About reports tvOS 26.6
(23L773) and 2160p UHD at 120 Hz. Holding the TV button over `input.hid`
opened Control Center with frosted tiles, and the VM's GPU task (attributed to
its launcher by `responsibility_get_pid_responsible_for_pid`) gained GPU time
meanwhile.

Native path, 2026-10-15 (VM `tv4k-native`, `vphone-launchpad-cli vm create
--device AppleTV14,1 --preset tvos-4k --no-template` with the local HD and
cloudOS IPSWs): `fw prepare` found the OTA already in `~/.vphone/ipsws/ota/`
under its catalog name, checked its manifest, and staged J255's tree and the 37
chunks; the staged chunks are byte-identical to `ipsw`'s. Restore and `cfw
install` (93 patches, userland extracted, GPU driver retargeted) completed and
vphoned answered on the first boot. The guest starts at TVSetup's Language
screen at 3840x2160 with the Siri Remote artwork of the 4K, `device.info`
reports tvOS 26.6, and the VM has four `ParavirtualizedGraphicsGPUTask`
processes, one of whose GPU time went from 0.27 s to 0.95 s over twelve focus
moves sent with `input.hid`. The installed Launchpad (2.9.2) predates the
Apple TV support in New Machine and ran the iOS template trim and setup boot
after the install; setup failed at the service profile, which has no TV port.
That does not touch the steps above, and the guest booted normally afterwards.

Open issue, display freeze on the 4K: after some time of use, mostly after the
app switcher, `tvtest-4k` stopped updating its screen. Input still reached
PineBoard, `input.hid` and vphoned kept answering, the GPU task kept gaining
GPU time and the host kept scanning out the last frame. A guest spindump
(`/usr/sbin/spindump -notarget 8 10` started as a launchd job through vphoned's
`services.load`, symbols from `ipsw dyld a2s`) showed
`com.apple.coreanimation.display.primary`
(`CA::WindowServer::IOMFBServer::thread_body`) starved while the rest of
backboardd ran. The HD never froze. A 20-minute soak (launch Settings, move
focus, open the app switcher, then check that holding the TV button changes
the screen) found no freeze at 60 Hz (87 cycles, `kernel-cfw-display_promotion`
blocked) or at 120 Hz (40 cycles), so the refresh rate is not shown to be the
cause and the trigger is still unknown.


Apps, video, long-term stability and Apple services are untested.

## tvOS 27 on the Apple TV 4K

tvOS 27 dropped the Apple TV HD (AppleTV5,3) and the first 4K (AppleTV6,2);
AppleDB lists 27.0 (24J361) and the 27.2 betas for AppleTV11,1 and AppleTV14,1
only, as OTAs and recovery images, with no IPSW for any device. The 27.0 full
OTA for AppleTV14,1 is a 4.83 GB AEA archive whose key AppleDB records. Its
layout is the 26.6 one: monolithic, no cryptex, `payloadv2` chunks, the root
filesystem's `.mtree`, `.root_hash` and `.trustcache`, and the J255 device tree.
(Checked on the AppleTV11,1 27.0 OTA, a plain zip, from its central directory.)

The 27.0 OTA needs a Mac on macOS 27. Its `payloadv2` chunks are `pbzm`, not
`pbzx`: LZRAVEN (`COMPRESSION_LZRAVEN`, 0xD05), which libcompression gained in
macOS 27, and a chunk's first block decodes to `YAA1` only there. On macOS
26.6.2 neither AppleArchive nor `aa` reads it, and the creation failed after
the restore, when `cfw install` unpacked the userland (2026-10-23). The catalog
records the requirement (`VPhoneOTARelease.minimumHostMacOS`): on an older Mac
`fw catalog` and the default pairing stop at tvOS 26.6, an explicit 27.0 source
is refused before anything is downloaded, and staging refuses a `pbzm` chunk by
name.

So a 27 guest is the 26.6 one with a later OTA: the HD's last IPSW, 26.6, is
the restore base and only the userland changes. `VPhoneOTARelease.baseVersion`
records the base an OTA goes over. The 4K's tvOS 27.0 pairing names the OTA
itself, and `fw prepare` maps a catalog OTA given as `--iphone-source` to its
base IPSW and stages that OTA:

```zsh
vphone-launchpad-cli vm create tv27 --device AppleTV14,1 --preset tvos-4k --no-template \
  --iphone-source https://updates.cdn-apple.com/2026FallFCS/fbf3c544-b770-4756-9cca-abfb2d3cb65e/com_apple_MobileAsset_SoftwareUpdate/9bf3ad6ac49c25016599bbb77d8ea1c612cb745eb7ee9e502af1926c860b7e18.aea \
  --cloudos-source https://updates.cdn-apple.com/private-cloud-compute/c0ecdb4b310cf5239ab2b248dd3098eec297dc5aa3bbe6ada27273262b0b8b64
```

`fw prepare` also writes `OTA-SystemVersion.plist` (the OTA's version and
build) into the restore tree, and the pipeline takes the base version from it
before `iPhone-BuildManifest.plist`: the guest patches meet the 27 userland, not
the 26.6 one, so the plan has to resolve for 27. The `tvos-4k` preset turns on
the iOS 27 shared-cache patches (`FirmwarePatchSetCatalog.tvOS27UserlandPatches`:
`dyld-boot-iomfb_force_kern`, `dyld-boot-lockdown_mode`,
`dyld-boot-lsd_embedded_reg`, `dyld-boot-maxslide`, `dyld-boot-xpc_lwcr`), which
an arm64e TV guest admits; each is gated on 27, so a 26.6 4K never meets them.
The iOS 27 kernel patches (`kernel-boot-iomfb_swapend` and the others gated on
27) come with the plan's version. `system-tv-exp-ota_userland` was gated on 26
and a 27 plan dropped it: the HD's plain-arm64 26.6 userland then booted on the
J255 identity and panicked at first boot. It now applies from 26.0 on, and `cfw
install` refuses a full install of a device without an IPSW whose plan lacks it.

Result, 2026-10-16 (VM `tv27-4k`, cloudOS 26.4, 104 patches): first boot
reached TVSetup's Language screen and vphoned answered. `device.info` reports
AppleTV14,1 at version 27.0.0 with a 1920x1080-point screen at 2x;
screenshots are 3840x2160. The host window shows the guest screen, so tvOS 27,
like iOS 27, presents through `_virt_Swap*` and needs the force-kern patch on
the 26.4 kernel. Six focus moves over `input.hid` moved the selection to
Deutsch (the title became "Sprache"), and the VM's paravirtual GPU task gained
0.31 s of GPU time meanwhile. locationd, backboardd and PineBoard kept their
pids over a minute. The vphoned `services.print` RPC kills vphoned on this
guest every time (launchd restarts it within seconds), as icli's launchd session
lookup does on tvOS; other RPCs work. The locationd startup deadlock iOS 27
userlands hit on the 26.4 kernel (`Research/Guest/locationd_startup_deadlock.md`)
has not been measured over repeated boots here.
