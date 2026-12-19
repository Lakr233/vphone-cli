# OpenSEP

`OpenSEP.bin` is the SEP boot ROM every machine runs, in place of Apple's
`AVPSEPBooter.vresearch1.bin`. It is
[OpenSEP](https://github.com/owngoal-dev/OpenSEP), an open-source SEP boot ROM
compatible with AVPSEPBooter, built from source for the `vresearch1` platform.
`StageBundle.sh` copies the image and its license to
`VPhone.bundle/Contents/Resources/OpenSEP/`, and `vm new` copies the image into
each new machine folder.

| | |
| --- | --- |
| Source | `https://github.com/owngoal-dev/OpenSEP` |
| Commit | `bcb8aadee76e90c4318550d278f1921bd0d28c62` |
| Patches | `patches/*.patch`, applied in order (none) |
| Target | `make PLATFORM=vresearch1 build/OpenSEP.bin` |
| Toolchain | Homebrew LLVM 23.1.4 (`clang`, `llvm-objcopy`), Homebrew LLD 23.1.4 |
| SHA-256 | `c4941d3447fe76850a91149667f21b565d196ef437a398355a55a8c067af5f05` |
| Size | 147576 bytes (the SEP ROM window is `0x29000`, 167936) |

The image is checked in rather than built by the `VPhone` scheme, so building
the bundle needs no cross toolchain. To move to another commit, or to check
that this file is what the commit builds, run
`VPhoneExecutable/VPhoneVirtualization/Build/UpdateOpenSEP.sh` (see its
header). It clones and builds outside the repository and needs
`brew install llvm lld`.

## Patches

None. The initial import, `39ff3d7`, read two t8110 addresses that
Virtualization.framework backs only for a guest with about 7.5 GiB of memory
or more: the warm-boot mark at `0x2_3D2E_4804`, which stopped DFU, and the
DART at `0x2_5D2C_0000`, which broke a restore after NORData. vphone carried
both fixes until upstream took them in
[owngoal-dev/OpenSEP#1](https://github.com/owngoal-dev/OpenSEP/pull/1). The pin
is `main` at `bcb8aad`. Since that PR's head `8b1633f`, the previous pin, `main`
has gained four boot and mailbox milestones in the SEP event ring (no new
output, mailbox messages unchanged) and Makefile fixes for switching platforms
and finding Homebrew's LLVM. `Research/Firmware/opensep_sep_rom.md` has the
evidence.

If vphone needs a change upstream has not taken yet, put it in
`patches/` as a `git format-patch` file. `UpdateOpenSEP.sh` applies patches in
order and refuses one that no longer applies. Delete a patch once the pin
moves past it.

## License

`LICENSE` is OpenSEP's license as published at that commit: MIT. The image
also carries two pieces of public Apple data, as OpenSEP's README describes:
the Apple DDI Secure Boot Root CA - G1 certificate, and a table of published
per-build SEP firmware keys for iPhone14,4 that a `vresearch1` machine does not
use (its `vphone600` SEP firmware is not encrypted).

What the ROM expects from the host (memory map, mailbox, SEP firmware image)
and how vphone uses it is described in `Research/Firmware/opensep_sep_rom.md`.
