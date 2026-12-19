# VPhoneHypervisor

Standalone, Full-SIP ARM64 `Hypervisor.framework` virtual machine monitor for Apple `vresearch1` / `vphone600` (`vphone600ap`, `vresearch101ap`, `j410ap`) boot chains — requiring **only** the public `com.apple.security.hypervisor` entitlement with **Full System Integrity Protection (`csrutil status: enabled`)**.

## Architecture

| File | Role |
| --- | --- |
| `vphone_hv.h` | Shared C ABI for platform constants, VirtIO-PCI, Metal GPU, OpenSEP/SEPOS, SMP/PSCI, Firmware/DT, and Shadow MMU |
| `vphone_hv_periph.h` | Public C ABI for extended VirtIO PCI peripherals (`net` FD bridge, `rng`, `input` touch/kbd, `snd`, multi-port `vsock`) and `PL061` / `pvpanic` MMIO |
| `vphone_hv_ui.h` | Public C ABI for the interactive AppKit + Metal `CAMetalLayer` GUI window (`vphone_ui_run_window` / `vphone_ui_stop`) |
| `vphone_hv_main.c` | Hot-path `hv_vcpu_run` trap-and-emulate engine, startup hardware scratchpad register probe (`AMAIR_EL1`, `AFSR0_EL1`, `MDCCINT_EL1`, `DBGBVR4/5_EL1`) with zero-trap GXF register file + automatic S3 fallback, nested-pmap + cross-CPU shadow sync kick, split EL1/GL1 PAC + EL0 plain-`arm64` No-PAC trampoline, dynamic `VBAR_GL1` hooking, `AppleS8000AES` DMA + SPI 50, CLI |
| `vphone_hv_fw.c` | Zero-hardcoded-offset Mach-O (`LC_SEGMENT_64` / `LC_UNIXTHREAD`) loader, DER `IMG4`/`IM4P` + LZFSE/LZSS auto-unwrapper, dynamic kernel/SPTM hook locator, recursive Apple DeviceTree builder |
| `vphone_hv_shadow.c` | Per-vCPU O(1) dirty-VA + SPRR-delta (`idx_mask`) + 512-entry (256x2 2-way) root-cached `Shadow TTBR0` translating Apple SPRR `EL0` attributes to architectural ARMv8 PTEs while preserving 16-bit ASIDs |
| `vphone_hv_pci.c` | PCIe ECAM (`0x40000000`), BARs (`0x50000000+`), MSI-X + INTx fallback (`0x1fff0040`), Modern VirtIO 1.0 `blk` (`00:01.0`, `queue_size=512`), dual-port `vsock` (`00:02.0`, `1339` `vphoned` + `1338` camera), `net` (`00:03.0`, userspace `SOCK_DGRAM` FD bridge), `rng` (`00:04.0`), `input` multi-touch (`00:05.0`) + keyboard (`00:06.0`), and `snd` (`00:07.0`, macOS `AudioToolbox` PCM output) |
| `vphone_hv_periph.c` | ARM PrimeCell `PL061` GPIO button controller (`0x20060000`, `SPI 37`: Home / Power / Vol+ / Vol-) and `pvpanic` (`0x20070000`) |
| `vphone_hv_gpu.m` | macOS `ParavirtualizedGraphics.framework` (`PGCreateDeviceWithDescriptor` + `PGMemoryMapDescriptor` + `PGIOSurfaceHostDevice`) Metal GPU (`0x30200000`, SPI 49) & IOSurface (`0x30210000`, SPI 48) bridge, interactive AppKit + `CAMetalLayer` live display window (zero CPU readback), and headless PNG frame export |
| `vphone_hv_sep.c` | Dual-VM `fork()` isolated `OpenSEP` -> real `AppleSEPOS` (`TZ0` `0x06000000`, dedicated `hv_gic`, `ACFG`, `VSTR` `sep_storage.bin`, signed `sep-firmware.img4`) over bidirectional 4/8/16-byte AKF Mailbox (`0x30250000`, SPI 52/53) + Multi-vCPU `SMP`/`PSCI` (`PSCI_CPU_ON`) manager |

## Build (Full SIP, Zero External Dependencies)

Requires only Apple Command Line Tools / Xcode (`clang`, `codesign`) on Apple Silicon (M3 or newer) with macOS 15.2+ (verified on macOS 27.2.1 & 27.3 across Apple M3 Ultra, M4 [CLT-only], M5 Pro, and M6):

```sh
cd VPhoneHypervisor
make clean && make
codesign -d --entitlements - ./vphone-hv
```

## Quick Test on Apple Silicon (Full SIP)

Stage firmware files (`.im4p`, `.img4`, or unwrapped `.raw` — auto-detected) into a directory (e.g. `fw/`):
- `sptm.im4p`, `txm.im4p`, `kc.im4p`, `dt.im4p`, `trustcache.im4p`, `ramdisk.im4p`, `sep-firmware.img4` (or `sep-firmware.im4p`), `OpenSEP.bin`, and optional `sep_storage.bin` (512 KiB `SEPStorage` for encrypted APFS unlock)

```sh
# 1. Dual-core CloudOS 26.4 / 27.2 restore ramdisk boot (VirtIO-PCI + Metal PGDevice + OpenSEP)
./vphone-hv --fw-dir ./fw --smp 2 --wd 14 --png frame.png

# 2. Quad-core AP SMP (4 AP vCPUs + concurrent OpenSEP = 5 vCPUs)
./vphone-hv --fw-dir ./fw --smp 4 --wd 14

# 3. Pre-boot real Apple SEPOS in TZ0 (0x06000000) in an isolated forked hv_vm alongside XNU
./vphone-hv --fw-dir ./fw --smp 4 --sepos-preboot --wd 14

# 4. Full stock encrypted iOS / iPadOS 27.0.1 APFS boot (live AppleSEPOS + SpringBoard + vphoned VSOCK)
./vphone-hv --fw-dir ./fw-ios27 --smp 4 --dram-mb 8192 --boot-disk --disk /path/to/Disk.cow.img \
  --boot-manifest-hash <96-hex-char-preboot-uuid> --wd 180 --png frame.png
# While booted, query stock guest vphoned over VirtIO-vsock (/tmp/vphone_vsock.sock -> CID 3:1339):
curl --unix-socket /tmp/vphone_vsock.sock http://localhost/v1/health
```

## CLI Options

| Flag | Default | Description |
| --- | --- | --- |
| `--fw-dir <dir>` | `fw` | Directory containing `sptm`, `txm`, `kc`, `dt`, `trustcache`, `ramdisk`, `sep-firmware`, `OpenSEP.bin` |
| `--smp <1..4>` | `2` | Number of AP vCPUs (`MPIDR_EL1` `0x80000000..0x80000003`) |
| `--dram-mb <MB>` | `2048` | Guest DRAM size in MiB (minimum `512`; use `4096` for full iOS `Disk.img`) |
| `--boot-disk` | off | Omit `RAMDisk` and boot directly from PCIe VirtIO-blk (`rd=disk0s1`) |
| `--disk <path>` | `virtio_apfs_root.img` | Backing image for VirtIO-blk (`00:01.0`) |
| `--cmdline <str>` | auto | Override Darwin `boot-args` |
| `--boot-manifest-hash <hex>` | zeroed | 48-byte (96 hex chars) `/chosen/boot-manifest-hash` for Preboot/Cryptex1 |
| `--sepos-preboot` | off | Launch `OpenSEP` -> `AppleSEPOS` (`TZ0` `0x06000000`) immediately inside a `fork()`-isolated `hv_vm` with its own dedicated `hv_gic` (also boots on-demand from `AppleSEPManager` when `sep-firmware.img4` + `sep_storage.bin` are present) |
| `--width <W> --height <H>` | `1488x2266` | `PGDisplay` portrait framebuffer dimensions |
| `--headless` | off | Run without opening the interactive AppKit + Metal display window (auto-enabled when `--wd > 0` or `--png` is set) |
| `--png <path>` | none | Export live rendered `PGDisplay` Metal frame to PNG on exit |
| `--vsock-sock <path>` | `/tmp/vphone_vsock.sock` | Host Unix socket bridged to guest VirtIO-vsock CID `3` port `1339` (`vphoned`) |
| `--camera-sock <path>` | none | Optional host Unix socket bridged to guest VirtIO-vsock CID `3` port `1338` (camera) |
| `--mac <xx:xx:xx:xx:xx:xx>` | `52:54:00:12:34:56` | VirtIO-net (`00:03.0`) guest MAC address |
| `--net-fd <fd>` | none | Inherited `AF_UNIX` `SOCK_DGRAM` file descriptor bridged to `VPhoneUserspaceNetwork` (full NAT/DHCP/DNS/VPN/SOCKS5/port-forwarding with zero root or `vmnet` entitlement) |
| `--sep-storage <path>` | `<fw-dir>/sep_storage.bin` | Override backing `SEPStorage` file path (isolated per machine) |
| `--opensep <path>` | `<fw-dir>/OpenSEP.bin` | Override `OpenSEP.bin` image path |
| `--config <path>` | none | Machine `config.plist` path tag for `vphone-cli` process ownership and `vm stop` |
| `--wd <sec>` | `14` | Bounded watchdog duration in seconds (`0` disables watchdog) |
| `--verbose` | off | Verbose VMM trap logging |

## `VPhone.bundle` & `vphone-cli` Integration

`VPhone.bundle` builds and stages `Contents/MacOS/vphone-hv` (ad hoc signed with **only** `com.apple.security.hypervisor = true`, enforced by `ValidateBundle.sh`) as the default `vphone-cli` backend (`--backend hypervisor`). It is used by `vm create` (from IPSWs or `--template`), `vm launch`, DFU restore (`vm launch --dfu`, then `restore`), `vm template setup`, `host preflight` and `vm stop`; `vm new` and `vm config` record the backend per machine. `cfw install` does not boot a guest: it mounts the guest disk on the host as root. `VPhoneHypervisor/` stays self-contained for standalone builds, and `vphone-vm` (`--backend pv3`) remains for PV=3 research workflows.
