# OpenAVB

`OpenAVB.bin` is the boot ROM every machine runs, in place of Apple's
`AVPBooter.vresearch1.bin`. It is
[OpenAVB](https://github.com/owngoal-dev/OpenAVB), an open-source AArch64
boot ROM compatible with AVPBooter, built from source. `StageBundle.sh` copies
the image and its licenses to `VPhone.bundle/Contents/Resources/OpenAVB/`, and `vm new` copies
the image into each new machine folder.

| | |
| --- | --- |
| Source | `https://github.com/owngoal-dev/OpenAVB` |
| Commit | `07a75a39ee020e13dfd6f8aa5f3ce9497cd024a9` |
| Patches | `patches/*.patch`, applied in order (none) |
| Target | `make build/OpenAVB.bin` |
| Toolchain | Homebrew LLVM 23.1.4 (`clang`, `llvm-objcopy`), Homebrew LLD 23.1.4 |
| SHA-256 | `21079f77262b2c53d9f7a11cce493f0438cde46d82a0cd8b5c58fc8d53068dcd` |
| Size | 460057 bytes |

The image is checked in rather than built by the `VPhone` scheme, so building
the bundle needs no cross toolchain. To move to another commit, or to check
that this file is what the commit builds, run
`VPhoneExecutable/VPhoneVirtualization/Build/UpdateOpenAVB.sh` (see its
header). It clones and builds outside the repository and needs
`brew install llvm lld`.

## Patches

None: every change vphone needed is upstream. OpenAVB's first commit, `54b67bf`, did not run under
Virtualization.framework. Five changes found on live machines made it boot and
restore, and upstream took them in
[owngoal-dev/OpenAVB#1](https://github.com/owngoal-dev/OpenAVB/pull/1), now
part of `115169e`. A sixth let a guest reboot: after a reboot the SEP restarts
together with the ROM, a request sent before it was up was dropped, and every
reboot hung, so the ROM now waits for the SEP's first message before sending.
Upstream took it in
[owngoal-dev/OpenAVB#2](https://github.com/owngoal-dev/OpenAVB/pull/2). A
seventh lets a guest with less than about 7.5 GiB of memory boot: the ROM
published the LLB manifest digest into the t8110 SIDP block at `0x2_3D2E_0044`,
which Virtualization.framework does not back there, and now skips it when the
chip ID register reads 0. Upstream took it in
[owngoal-dev/OpenAVB#3](https://github.com/owngoal-dev/OpenAVB/pull/3). An
eighth lets an iOS 27 LLB boot: the ROM hands LLB its entropy request over the
descriptor transport, whose fifth operation, SET_HAS_DATA, marks a written
request as holding data. AVPBooter sends it after every write and OpenAVB did
not; the iOS 27 LLB asks HAS_DATA first, finds nothing, and panics
(`iBoot Panic: …:73`). vphone carried this as a patch until upstream took it in
[owngoal-dev/OpenAVB#4](https://github.com/owngoal-dev/OpenAVB/pull/4).

The pin is `main` at that PR's merge, `07a75a3`. Since `65a776e`, the previous
pin, `main` has also gained boot-stage and failure lines on the ROM's UART
(eight more `OpenBootROM:` lines in a DFU boot) and changes to the device-tree
edits the ROM makes at the SPTM handoff, so no PR head carries everything.
`Research/Firmware/openavb_boot_rom.md` has the evidence for each change.

If vphone needs a change upstream has not taken yet, put it in `patches/` as a
`git format-patch` file. `UpdateOpenAVB.sh` applies patches in order and
refuses one that no longer applies. Delete a patch once the pin moves past it.

## License

`LICENSE` is OpenAVB's license as published at that commit: MIT for OpenAVB's
own code, with the third-party notices it lists. A few files built into the
image are APSL-2.0 (`APSL-2.0.txt`); their modified source is the public
repository above.

What the ROM expects from the host (the patch store, the stage-0 image
identity uploaded before iBSS, LZFSE payloads) is described in
`Research/Firmware/openavb_boot_rom.md`.
