# `patch-launchd-jetsam`: launchd's jetsam category guard

Source: `CustomFirmwareJetsamPatcher`
(`FirmwarePatcher/CustomFirmware/ExecutablePatches/Jetsam`). Used by
`system-launchd-boot-jetsam_panic_guard_bypass` in the installer and by
`filesystem-exp-launchd_jetsam_panic_guard` in the restore merge.

## What launchd does

launchd reads a jetsam properties file for the board, and merges further files
over it, such as the one a Developer disk image or a cryptex brings. Each entry
of such an overlay passes one function, called with the entry's name and value.
It returns true to go on with the next entry:

1. The name is `Global`, or the value has the wrong type: pass over the entry.
2. The category was never loaded from the board's own file: format
   `jetsam property category (%s) is not initialized` and end launchd. PID 1
   ends, so the kernel panics.
3. Otherwise take the entry's limits.

A guest whose device tree names no jetsam file has loaded no category, so the
first overlay ends it.

## The patch

The check of step 2 is a conditional branch into the block that ends launchd.
The patch sends that branch to the block that passes over an entry and keeps
its condition. An entry of a category that is not loaded is passed over; an
entry of a loaded category still applies.

The site is found from the message, and every step has one answer or the patch
is refused:

1. The whole C string is in the image once.
2. One `adrp` + `add` pair refers to it.
3. `LC_FUNCTION_STARTS` gives the function around that reference. The three
   ways to sign a return address (none, `pacibsp`, `pacibsppc`) need no
   pattern of their own.
4. The block that holds the reference begins at a branch target, and nothing
   falls through into it.
5. One conditional branch leads there. This is the guard.
6. One block that returns true is reached by another conditional branch ahead of
   the guard. This is the new target.

A second run finds a failure block that no branch reaches and reports it as
patched. The branch is encoded with `ARM64Encoder` and decoded again before it
is written.

## Sites

Offline runs on the launchd of each release, on copies.

| System | Function | Former site | Guard | Failure block | New target |
| --- | --- | --- | --- | --- | --- |
| iPhone17,3, iPhone18,2 and iPad 27.3.1 (arm64e) | `0xFAD0` | `0xFB08` `cbz w0` | `0xFB34` `tbz w9, #2` | `0xFB74` | `0xFB5C` |
| iPhone Duo 27.3.1 (arm64e.x1) | `0xF8F0` | `0xF928` `cbz w0` | `0xF954` `tbz w9, #2` | `0xF994` | `0xF97C` |
| iPhone17,3 27.2 (arm64e) | `0xFAE4` | `0xFB1C` `cbz w0` | `0xFB48` `tbz w9, #2` | `0xFB88` | `0xFB70` |
| iPhone Duo 27.2 (arm64e.x1) | `0xF904` | `0xF93C` `cbz w0` | `0xF968` `tbz w9, #2` | `0xF9A8` | `0xF990` |
| Apple Vision Pro 27.3.1 | `0xF7B0` | `0xF7E8` `cbz w0` | `0xF814` `tbz w9, #2` | `0xF854` | `0xF83C` |
| HomePod, HomeView and Apple TV 4K 27.3.1 | `0xF3EC` | `0xF424` `cbz w0` | `0xF450` `tbz w9, #2` | `0xF490` | `0xF478` |
| Apple Watch 27.3.1 | `0xF32C` | `0xF364` `cbz w0` | `0xF390` `tbz w9, #2` | `0xF3D0` | `0xF3B8` |
| iPhone17,3 26.6.2 (arm64e) | `0xE1AC` | `0xE1E0` `tbnz w0, #0` | `0xE20C` `tbz w9, #2` | `0xE254` | `0xE23C` |
| iOS 18.4 (22E252) | `0xD5C0` | `0xD5F4` `tbnz w0, #0` | `0xD620` `tbz w9, #2` | `0xD668` | `0xD650` |
| Apple TV HD 26.6.1 (arm64) | `0xCFEC` | `0xD01C` `tbnz w0, #0` | `0xD048` `tbz w9, #2` | `0xD090` | `0xD078` |

The former finder took the first conditional branch in the function that led to
a returning block. On all of these that is the branch after the comparison of
the name with `Global`. Made unconditional, it passed over every entry: launchd
no longer ended, and no overlay entry was ever applied. Where the prologue was
unknown (plain arm64 and arm64e.x1) it searched the `0x300` bytes ahead of the
reference, which can lie in another function.

## A launchd that carries the former edit

`cfw install` and `cfw update-environment` stage launchd from
`/sbin/launchd.bak` and make that copy from the live file when there is none.
A machine first patched by an earlier version has Apple's original there, so an
update replaces the former edit. Two cases start from an edited file:

- a machine restored with `filesystem-exp-launchd_jetsam_panic_guard`: the
  edit is in the restored system and there is no copy yet;
- a machine whose copy was removed.

There the finder would patch the guard and leave the former edit ahead of it,
which still drops every entry. So it looks for an unconditional branch to the
return block ahead of the guard:

- Directly after the comparison with `Global`, it is the former edit. The
  original follows from the function that was called: `strcmp` gives 0 for equal
  names (`cbz w0`), launchd's own helper returns `strcmp(a, b) == 0`
  (`tbnz w0, #0`). The helper is read, not assumed. The branch is put back and
  the guard is patched.
- After another comparison function, or with code behind it that nothing leads
  to, the patch is refused and asks for the original launchd.

A file with the former edit is never reported as patched. On every launchd in
the table, a file edited by the former patcher gives the same bytes as the
original does.
