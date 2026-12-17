# Host Setup

Boot existing or template-based `vphone` VMs (`vm create --template`, `vm launch`) on an Apple Silicon Mac with **Full System Integrity Protection (`csrutil status: enabled`)** via `vphone-hv` — no macOS Recovery changes, no `csrutil` flags, no `nvram boot-args`, and no AMFI allowlist required. Restoring a brand-new VM from raw IPSWs (DFU restore via `vphone-vm --dfu`) currently still uses the legacy PV=3 backend; see [Legacy Host Setup (SIP Relaxation / PV=3)](legacy-sip-host-setup.md) for that workflow.

You need an Apple Silicon Mac (M3 / M4 / M5 / M6 verified) running macOS 15 or newer.

## Recommended: Full SIP with `VPhoneHypervisor` (`vphone-hv`, default backend)

`VPhoneHypervisor` ships inside `VPhone.bundle/Contents/MacOS/vphone-hv` as the default `vphone-cli` backend (`--backend hypervisor`) and also builds standalone. It runs unmodified Apple `vresearch1` / `vphone600` (`SPTM -> TXM -> XNU -> arm64e EL0`) stacks directly on Apple's public `Hypervisor.framework` using **only** the public `com.apple.security.hypervisor` entitlement. Booting existing or template-based VMs runs entirely under Full SIP, while DFU restore from raw IPSWs continues to use `vphone-vm --dfu` (`--backend pv3`).

### Requirements

- **Full SIP enabled** (`csrutil status` reports `System Integrity Protection status: enabled.`).
- **Xcode Command Line Tools** (`xcode-select --install`) for standalone builds — full Xcode, Python, and Homebrew are not required at runtime.

### Using `vphone-cli` under Full SIP

```sh
vphone-cli host preflight                         # verifies vphone-hv (hypervisor) under Full SIP
vphone-cli vm create myphone --template <id>      # clones and boots from a template under Full SIP
vphone-cli vm launch myphone                      # launches with vphone-hv (default backend)
vphone-cli vm config myphone --backend pv3        # switch one VM to PV=3 advanced research mode
vphone-cli vm config myphone --backend hypervisor # switch back to Full-SIP hypervisor backend
```

### Standalone build and entitlement check

```sh
cd VPhoneHypervisor
make clean && make
codesign -d --entitlements - ./vphone-hv
```

The signed binary carries only:

```xml
com.apple.security.hypervisor = true
```

### Run a guest under Full SIP

Stage firmware files (`.im4p`, `.img4`, or unwrapped `.raw` — auto-detected) plus `OpenSEP.bin` into a directory (e.g. `./fw`), then run:

```sh
# Dual-core CloudOS boot (VirtIO-PCI + Metal ParavirtualizedGraphics + OpenSEP)
./vphone-hv --fw-dir ./fw --smp 2 --png frame.png --wd 16

# Quad-core AP SMP (4 AP vCPUs + OpenSEP = 5 concurrent vCPUs)
./vphone-hv --fw-dir ./fw --smp 4 --png frame.png --wd 14

# Concurrent real Apple SEPOS in TZ0 alongside dual-core XNU
./vphone-hv --fw-dir ./fw --smp 2 --sepos-preboot --png frame.png --wd 16

# Direct PCIe VirtIO-blk APFS root boot (4 GiB DRAM, no RAMDisk)
./vphone-hv --fw-dir ./fw --smp 2 --dram-mb 4096 --boot-disk \
  --disk /path/to/Disk.img --boot-manifest-hash <96-hex-char-uuid> --wd 30
```

See the [`VPhoneHypervisor` manual](../../../VPhoneHypervisor/README.md) and the [Full-SIP verification report](../../../Research/Host/sip_free_hypervisor_vphone600_verification.md) for architecture details and the multi-generation Apple Silicon compatibility matrix.

## Legacy backend: `Virtualization.framework` PV=3 (`vphone-vm`)

The older `VPhone.bundle` (`vphone-vm`) and Launchpad PV=3 backend relies on Apple-private `Virtualization.framework` entitlements, which require booting into macOS Recovery (`csrutil enable --without debug` and `csrutil allow-research-guests enable`) plus `vphone-escalator` allowlisting.

Those instructions are preserved in **[Legacy Host Setup (SIP Relaxation / PV=3)](legacy-sip-host-setup.md)**.

## See also

- [Legacy Host Setup (SIP Relaxation / PV=3)](legacy-sip-host-setup.md)
- [Quick Start](quick-start.md)
- [Create and Run a VM](../machines/create-and-run.md)
- [Troubleshooting](../help/troubleshooting.md)
