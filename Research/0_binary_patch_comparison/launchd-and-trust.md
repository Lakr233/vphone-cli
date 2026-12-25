[Patch comparison](../0_binary_patch_comparison.md)

# launchd and the trust cache

## The jetsam guard keeps the entries of loaded categories (2026-12-25)

Same declarations, `system-launchd-boot-jetsam_panic_guard_bypass` and
`filesystem-exp-launchd_jetsam_panic_guard`; another instruction.

| | Before | After |
| --- | --- | --- |
| Branch | the one after `strcmp(name, "Global")`: `cbz w0` or `tbnz w0, #0` → `b` | the one into the block that formats `jetsam property category (%s) is not initialized`: `tbz w9, #2, <failure>` → `tbz w9, #2, <next entry>` |
| Effect | launchd passes over every entry of a jetsam overlay | launchd passes over the entries of categories it has not loaded, and applies the others |
| Function bounds | `pacibsp`, else `0x300` bytes ahead of the message | `LC_FUNCTION_STARTS` |

The former site was wrong on every launchd checked (27.3.1 of iPhone, iPhone
Duo, iPad, Apple Watch, Apple TV 4K, HomePod and HomeView, Apple TV HD 26.6.1,
iOS 18.4). The guest stayed up, which hid it: a Developer disk image or a
cryptex brought limits that launchd dropped without a word. A launchd that still
carries the former edit gets Apple's branch back, or is refused. Method and site
table:
[`patch-launchd-jetsam`](../Patches/cfw_patch_launchd_jetsam.md).

The launchd and SystemHook spawn hooks multiply a spawn's jetsam limits as
Dopamine does. They wrote them at a fixed `0x48` in the spawn attributes. They
now let `posix_spawnattr_setjetsam_ext` write two known values into attributes
of their own and look those up, once in a process. When the two values are not
there as one pair, the limits stay as they are, and
`vphone-launchdhook-injection.log` says `jetsam-limits-not-raised-unknown-layout`.
A limit too large to be multiplied is left alone instead of overflowing.

Tests: `CustomFirmwareJetsamSyntheticTests` and, for the limits,
`make -C VPhoneGuestComponents test-jetsam-limits`. Offline runs prove the
site only; a guest still has to show that overlay limits apply.

## Current launchd hook (2026-09-25; isolated VM verification)

`cfw install` now places `launchdhook-vphone.dylib` and a diagnostic
`SystemHook-vphone.dylib` in `/usr/lib`, links `/vh` to the launchd hook,
inserts a weak `/vh` load command for the
launchd hook after `patch-launchd-jetsam`, and re-signs launchd. Until
2026-09-29 the hook also extended launchd's `Paths` and `LaunchDaemons`
cache values with the bootstrap's `Library/LaunchDaemons`, under distinct
`/System/Library/LaunchDaemons/vphone.*.plist` keys (the tested iOS 26.6.2
cache loader ignored `/var/jb/...` and `/Library/...` keys). Those jobs did
not match the plist path a package script boots out, so the hook no longer
touches `xpc_dictionary_get_value`: vphoned loads the bootstrap's daemons
after boot, as RootHide's `jbctl startup` does (`Research/roothide_loader_links.md`).
The old binary in `zqxwce/vphone-cli-storage` at `2ef6b06` uses the real
`/var/jb` key and `MSHookFunction` to intercept `xpc_dictionary_get_value`;
it also requires `/cores/systemhook.dylib` and `/cores/libellekit.dylib` at
startup. The bootstrap root is `/var/jb` or the one RootHide root vphoned
installs, `.jbroot-000114514191980C`; spawns look for it until it appears.
The hook also tries to remove PID 1's existing
jetsam limit and suppresses future fatal task-limit assignments for PID 1.
The launchd hook interposes PID 1's `posix_spawn` without loading ElleKit,
so process injection remains available before a package manager installs it. It adds
`DYLD_INSERT_LIBRARIES=/usr/lib/SystemHook-vphone.dylib` to `xpcproxy`,
directly spawned bootstrap programs, and app executables under the system
or application bundle paths. `SystemHook-vphone.dylib` interposes
`posix_spawnp` inside `xpcproxy` to carry that environment into the final
executable. Both stages preserve an existing `DYLD_INSERT_LIBRARIES`, avoid
duplicate insertion, and honor `DISABLE_TWEAKS`, `_SafeMode`, and
`_MSSafeMode` in the target environment. PID 1 logs child PID, executable
path, and spawn status under `/var/mobile/Library/Caches`. SystemHook logs
there when permitted and falls back to the app's own `Library/Caches` under
its sandboxed home directory.
SystemHook now carries the selected physical bootstrap path in
`VPHONE_JB_ROOT` and loads that root's `usr/lib/TweakLoader.dylib` for App
and bootstrap executables when it exists. ElleKit owns individual tweak
selection and loading. `xpcproxy` only propagates the hook; unrelated
system daemons do not load TweakLoader. Injected App and bootstrap processes
also propagate to targeted `posix_spawn`, `posix_spawnp`, and `execve` calls.
RootHide sandbox behavior and real ElleKit tweak loading still require
runtime validation.
On the rootless iOS 26.6.2 clone, `xpcproxy` called `posix_spawnp` for the
package probe, and the final daemon reported
`DYLD_INSERT_LIBRARIES=/usr/lib/SystemHook-vphone.dylib` and
`systemhook_loaded=1`, including after its timed restart. Hooking only PID 1
reached `xpcproxy` but did not reach the final daemon; the `posix_spawnp`
bridge closes that observed gap. With `DISABLE_TWEAKS=1` in that same daemon
plist, the final process instead reported `DYLD_INSERT_LIBRARIES=<absent>`
and `systemhook_loaded=0`; the bridge logged `decision=disabled`. This
chain was also tested with a RootHide-shaped `.jbroot-<16 hex>` fixture on the
cloned VM: launchd imported its plist, translated `/usr/bin/...` to the
physical randomized root, loaded ElleKit from that root, and the final
daemon reported `systemhook_loaded=1` both at load and after its timed
restart. This validates path handling and injection through the randomized
root, not a complete RootHide bootstrap or a real tweak package.
Apps use a separate direct launchd spawn path on this iOS 26.6.2 VM. On the
rootless clone, launchd logged the Calculator app spawn with PID 454 and
injection enabled; the app's own
`Library/Caches/vphone-systemhook.log` recorded the same PID and Calculator
executable path. The app reached the foreground and rendered normally.
In the subsequent chain-load test, a signed diagnostic `TweakLoader.dylib`
under the rootless bootstrap ran its constructor in the final daemon and in
Calculator PID 403. Calculator's sandboxed container recorded the physical
bootstrap path and a successful `dlopen`; the App stayed frontmost. Three
separate RunAtLoad daemon probes with `DISABLE_TWEAKS=1`, `_SafeMode=1`, and
`_MSSafeMode=1` each reported no `DYLD_INSERT_LIBRARIES` and
`systemhook_loaded=0` after reboot. This diagnostic library proves the
loading path, not real ElleKit or a tweak package.
On 2026-09-25, the launchd and SystemHook spawn bridges gained a shared
RootHide loader-link helper. Before a bootstrap executable is spawned, it
creates or validates the `.jbroot` link beside that executable, accepting
`/var` and `/private/var` spellings of the same root. On an isolated clone
of `vphone-27.0-cloudos-26.4`, Xrash and Irisin App launches each created a
missing link and reached the foreground. A dynamically loaded LaunchDaemon
did not traverse the observed interposers; it still needed its link before
service load. vphoned's initial fixed-directory link seeding remains in place.
A bootstrap CLI probe then spawned itself with explicit stripped
environments. Its `posix_spawn`, `posix_spawnp` (absolute program path), and
`execve` children all reported `systemhook_loaded=1`,
`VPHONE_JB_ROOT=/private/var/jb`, and the expected DYLD insertion. The first
attempt exposed an alias gap: a `/var/jb/...` path was not recognized as
the physical `/private/var/jb/...` root; both forms are now accepted.
The previous central-log-only probe could not observe sandboxed apps even
when SystemHook was loaded.
The cloned `vphone-launchdhook-lab-26.6.2` booted with the weak dylib and
retained a healthy vphoned API. Rootless and RootHide probes, each tested
after reboot, were imported and spawned by launchd. The RootHide probe's
plist named `/usr/bin/vphone-hook-daemon-probe`, which does not exist outside
its randomized root; successful spawn confirms the in-memory physical-path
translation. A read-only `MEMORYSTATUS_CMD_GET_MEMLIMIT_PROPERTIES` probe
returned active/inactive `-1/-1` for PID 1 with this hook. With `/vh`
removed but the existing `patch-launchd-jetsam` left in place, the same
probe returned `50/50` MB with fatal attributes. These tests used a cloned
VM disk and separate host API port; the original VM was not modified.
On 2026-09-25, the new interposed spawn hook was installed on the existing
`vphone-launchdhook-lab-26.6.2` rootless VM and read back byte-for-byte.
After a cold boot, launchd imported `wiki.qaq.ighostvtd.plist`; the service
and its `wiki.qaq.ighostvt.service` Mach endpoint were running. The daemon's
`DISABLE_TWEAKS=1` kept TweakLoader out of that process. Launchd logged a
successful Calculator spawn; Calculator reached the foreground and its own
sandbox log recorded `SystemHook-vphone.dylib` and a successful load of the
installed ElleKit `TweakLoader.dylib`. This checks the injection chain, but
does not prove that a particular tweak took effect.

## The stock launchd_cache_loader takes a re-signed launchd.plist (2026-11-01)

`minimal` used to keep one userland security patch,
`filesystem-boot-launchd_cache_loader_unsecure_cache_gate`, because vphoned's
entry in `/System/Library/xpc/launchd.plist` made the stock loader refuse the
file. It no longer needs it: `filesystem-boot-vphoned` signs the edited file
the way Apple signs it, and the static trust cache the restore image already
rebuilds (and TSS signs) carries the new cdhashes. The patch is now
`filesystem-exp-launchd_cache_loader_unsecure_cache_gate`, not boot-essential,
left out of `minimal` and `watchos`; `renamedPatches` migrates a VM's old
record. A Watch7,18 watchOS 26.4 (23T240) guest on cloudOS 26.4 (23E244),
restored with the gate blocked, booted to the pairing screen with vphoned up:
its stock loader logged "cdhash: … 0xeacd92f9… is trusted" for the re-signed
`launchd.plist.sig` and "Cache sent to launchd successfully" (2026-11-02).

What the loader checks (`/usr/libexec/launchd_cache_loader`, libxpc-2894.140.12,
iOS 18.6 22G86, read from the disassembly):

1. `0x100000a44`: the default paths, `/System/Library/xpc/launchd.plist` and
   `/System/Library/xpc/launchd.plist.sig` ("Code: %s Sig: %s").
2. `0x100000b2c`: `kern.bootargs`; with `launchd_unsecure_cache=` the
   `cbz x0` at `0x100000b58` falls into "Using unsecure cache" and skips 3-6.
   That `cbz` is what the old patch NOPs.
3. `SecStaticCodeCreateWithPath(plist)`, `SecCodeSetDetachedSignature(sig)`,
   `SecStaticCodeCheckValidity(code, 6)` (no executable or resource
   validation; errSecCSSignatureNotVerifiable, -67060, is let through).
4. `SecCodeCopySigningInformation` → `kSecCodeInfoUnique` (the cdhash) →
   `IOConnectCallMethod` selector 6 on `AppleMobileFileIntegrity`
   (`AppleMobileFileIntegrityUserClient::isCdhashInTrustCache` in the kernel
   log). Not found (`0xe00002f0`) logs "cdhash: %s is not in trust cache" and
   aborts (`abort_with_reason`).
5. `SecCodeMapMemory` attaches the signature to the vnode ("Failed to push
   signature to kernel" otherwise), so the pages read next are checked against
   the code directory.
6. `open`/`mmap` the plist, copy it into memory mapped into launchd ("Sending
   validated cache to launchd").

`launchd.plist.sig` is a detached ad hoc signature: a SuperBlob with a SHA-1
code directory, empty requirements, a SHA-256 alternate code directory, an
empty CMS wrapper and an identification wrapper (slot 0x10001) holding the
file's SHA-1. Both directories are version 0x20500, flags 0x10002 (ad hoc,
runtime), runtime version 11.0.0, 4 KiB pages, identifier
`launchd-<sha1 of the file>`. The stock static trust cache
(`043-19071-100.dmg.aea.trustcache`) lists both cdhashes of Apple's file
(`72c3cf9a…` SHA-256, `2e45eca3…` SHA-1), as it does those of
`extensions.plist.sig`. `cryptexctl generate-trust-cache` hashes Mach-O code
directories only, so the edited plist's new signature has to be added by hand.

`CustomFirmwareDetachedSignature` writes that signature: for 22G86's
`extensions.plist` it reproduces Apple's `extensions.plist.sig` byte for byte
(`codesign -s - -o runtime --pagesize 4096 --detached` differs only in its
0x20100 header). `resignLaunchdCache` replaces `launchd.plist.sig` (root:admin
0644) after vphoned's entry is merged; `createTrustcache` reads it back from the
image and hands `cryptexctl` a second `--base-trust-cache`, a raw version 1
trust cache with its two cdhashes. Apple's stale entries stay; nothing has
their bytes any more.

Checked on 2026-11-01: `vm create lcl-186 --preset minimal --device iPhone11,6`
(18.6 22G86 on cloudOS 22G86, bundle 2.12.2-local.442efa84) signed the plist
(`c6a34260…` SHA-1, `b4ace6ca…` SHA-256), the rebuilt `new.trustcache` held
both, the patch log listed the gate under "Turned off", and the boot log shows
the secure path:

```
Code: /System/Library/xpc/launchd.plist Sig: /System/Library/xpc/launchd.plist.sig
…isCdhashInTrustCache…: Returning IOReturn 0x0 to process 28
cdhash: {length = 20, bytes = 0xb4ace6cacd1e77cf9b8546e7c9bed89a0914462e} is trusted
Attached signature to file, checking ...
Sending validated cache to launchd
Cache sent to launchd successfully
```

with no "Using unsecure cache". SpringBoard came up and `guest rpc
processes.list` answered from `/usr/bin/vphoned`.

## Launch-constraint categories in the rebuilt static trust cache (2026-11-02)

`filesystem-boot-cryptex_merge` rebuilds the static trust cache with
`cryptexctl generate-trust-cache`, which writes a version 1 cache: entries of
cdhash, hash type and flags, no launch-constraint category. Apple's iOS trust
caches (the OS's `StaticTrustCache`, `Cryptex1,SystemTrustCache` and
`Cryptex1,AppTrustCache`) are version 2 and give each cdhash a category, so on
a `minimal` guest every system service ran with category 0 and the kernel
logged `Launch Constraint Violation (not enforcing) … launched as a system
service unexpectedly but met System Service constraints` for each: 212 lines
(355 distinct programs) in lcl-186's serial log of one 18.6 Minimal boot,
303 lines (898 occurrences) in `iphone-265.log`, a 26.5 Minimal boot.

`createTrustcache` now rewrites cryptexctl's output as version 2
(`TrustCache.withConstraintCategories`): each entry gets the category its
cdhash has in Apple's three caches; a file the merge signs again gets the
category its IPSW cdhashes had (`resignedCDHashes`: `launchd_cache_loader`
where it is still patched, mobileactivationd, and the detached
`launchd.plist.sig` of "The stock launchd_cache_loader takes a re-signed
launchd.plist"); what Apple's caches do not list (vphoned, its Swift library,
the GPU driver bundle, kexts Apple left out) keeps 0. Entries, order, flags,
UUID and the IM4P's type and description stay as cryptexctl wrote them.

The detached signature's cdhashes reach cryptexctl through the second base
trust cache and are in none of Apple's caches. Apple's 22G86 static trust
cache (`043-19071-100.dmg.aea.trustcache`) gives both cdhashes of its own
`launchd.plist.sig` (`72c3cf9a…` SHA-256, `2e45eca3…` SHA-1) category 2, and
`resignLaunchdCache` maps the new cdhashes to those. Apple's 26.5 static
trust cache (`094-54920-099.dmg.aea.trustcache`) does the same for its
`launchd.plist.sig` (`b2f662df…` SHA-1, `cb7da9ce…` SHA-256).

Checked on 2026-11-02 with two `minimal` guests that also carried the other
Minimal changes of that week (a stock LLB with only iBEC's image-4 callback
patched, vphoned's paravirtual user-client entitlements, the restore tree
published as clones). int-186 (iPhone11,6 18.6 22G86 on cloudOS 22G86, bundle
2.12.2-local.c632b261), patch log:

```
[+] Apple's launchd.plist.sig: cdhash 2e45eca3ba25f02a7166775802481dfadaa2757c
[+] Apple's launchd.plist.sig: cdhash 72c3cf9a1de7d4eb05fe0da99889cbb47ab41afc
[+] Signed launchd.plist: cdhash c6a34260… (hash type 1)
[+] Signed launchd.plist: cdhash b4ace6ca… (hash type 2)
[+] Constraint categories for 6228 of 6693 trust cache entries
[+] Re-signed cdhash 5c5eb26e… (hash type 2): category 3      (mobileactivationd)
[+] Re-signed cdhash b4ace6ca… (hash type 2): category 2
[+] Re-signed cdhash c6a34260… (hash type 1): category 2
```

The installed `new.trustcache` is version 2, 3428 CDHashes, with both new
cdhashes at category 2. A reboot's unified log (Persist tracev3 pulled with
`guest pull` and read with `log show` over a hand-built archive, since the
stock LLB passes no serial boot-args) shows:

- `isCdhashInTrustCache … Process 28 is checking if a cdhash is in the trust
  cache` / `Returning IOReturn 0x0 to process 28`, the same pid and pair
  lcl-186's serial log shows just before `cdhash: … b4ace6ca… is trusted`.
  The loader's own lines are not in the persisted log (it runs before logd).
- Two `Launch Constraint Violation (not enforcing) … met System Service
  constraints` lines, for `/usr/libexec/init_exclavekit` and
  `/usr/bin/vphoned`, both at category 0 because Apple's caches do not list
  them.
- No `Launch Constraint Violation (enforcing)`, no CODESIGNING exit, no crash
  report (`idevicecrashreport -k`: only `restore_perform.txt`);
  launchd_cache_loader, mobileactivationd and vphoned ran.

int-265 (iPhone17,3 26.5 23F77 on cloudOS 23F75) was built with `minimal`
plus `--allow llb-boot-boot_args --allow ibec-boot-boot_args`, so that the
host serial log has the boot. Its patch log gives 6729 of 7277 entries a
category, the new `launchd.plist.sig` cdhashes (`4230469c…`, `20f70244…`)
category 2 and mobileactivationd's category 3, and the serial log shows the
secure path:

```
Code: /System/Library/xpc/launchd.plist Sig: /System/Library/xpc/launchd.plist.sig
cdhash: {length = 20, bytes = 0x20f702440c87a4d86aa49deca652100424c19381} is trusted
Attached signature to file, checking ...
Sending validated cache to launchd
Cache sent to launchd successfully
```

with three `Launch Constraint Violation (not enforcing)` lines
(`MobileAssetEarlyBootTask`, `init_exclavekit`, `vphoned`), no enforcing
violation and no crash report.
