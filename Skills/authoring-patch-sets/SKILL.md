---
name: authoring-patch-sets
description: Declare a new firmware patch in a vphone patch set, add a patch set, or write a patch preset. Use when adding or changing a patch in FirmwarePatcher, when a patch is missed on a new release, when a patch should be selectable or off by default, or when building an out-of-tree .vphonepatchset.
---

# Authoring Patch Sets

Every patch this project applies is declared in a **patch set**, selected by a
**preset**, and written only if the **gate** says so. A patch that exists in code
but in no manifest still applies — it just cannot be turned off, and it prints a
warning on every run. Declaring it is what makes it real.

**The rule:** a patch is located by meaning and never by release or build. It is
on when its site is found. A site that is not found on a new release is a fault
of the finder, and the finder gets repaired. See [Outcomes](#outcomes).

## The Three Layers

| Layer | Type | Where |
| --- | --- | --- |
| A patch | `VPhonePatchDeclaration` | a set's `patches` array |
| A set | `VPhonePatchSetManifest` | `FirmwarePatcher/PatchSets/*.swift`, or a `.vphonepatchset`'s `Contents/Resources/Manifest.plist` |
| A preset | `VPhonePatchPreset` | `VPhoneExecutable/VPhoneVirtualization/Resources/patches_presets/*.plist` |

The types live in `VPhoneExecutable/VPhoneCommand/VPhonePatchKit/PatchSet/`. The
in-tree sets and the shipped presets live in
`VPhoneExecutable/VPhoneCommand/FirmwarePatcher/PatchSets/`, listed by
`FirmwarePatchSetCatalog`.

## Adding a Patch to an Existing Set

1. **Write the patch as usual.** Nothing about patch code changes: same
   `ARM64Disassembler` matching, same `ARM64Encoder` / `ARM64` constants for
   replacement bytes, same `emit(...)`. Follow the kernel patcher guardrails in
   `AGENTS.md`.

2. **Note the record identifier your patch emits** — the `patchID:` you pass to
   `emit`. That is what ties the patch to its declaration.

3. **Declare it** in the right set, with the identifier being the record
   identifier, or the part before `.<site>` when the patch writes several
   sites. Name it by the scheme in [Naming](#naming):

   ```swift
   VPhonePatchDeclaration(
       identifier: "kernel-boot-my_patch",
       title: "What it is, in three or four words",
       summary: "What it does and why the guest needs it. One or two sentences.",
       target: .firmware(.kernelcache),
       bootEssential: true,
   )
   ```

4. **Build and run the golden corpus.** A record no declaration covers prints
   `[!] <component>: <id> is declared by no patch set; applying it anyway`. Grep
   the logs for `declared by no patch set` — it must be absent.

### Naming

A patch identifier is `{component}-{effect}-{name}`, hyphen-separated:

- **component** — where the bytes land: `avpbooter`, `ibss`, `ibec`, `llb`,
  `txm`, `kernel`, `devicetree`, `dyld` (the shared cache), `preboot`, or
  `system-<binary>` for a guest system binary or file
  (`system-seputil-boot-gigalocker_uuid`, `system-vphoned-boot-install`).
- **effect** — derived, never chosen: `boot` if `bootEssential`, else `exp` if
  `standard` leaves it off, else `cfw`. A patch that changes either property is
  renamed with it.
- **name** — snake_case, `[a-z0-9_]`, no dots or hyphens.

`Every patch identifier names its component, effect and patch` in
`FirmwarePatchSetCatalogTests` checks the shape, the effect and uniqueness for
every bundled declaration.

### Identifiers Are the Contract

A declaration covers its own record and any record `<identifier>.<site>` —
only a dot starts a site:

- `kernel-boot-kcall10` covers `kernel-boot-kcall10.sy_call`, `kernel-boot-kcall10.sy_munge`, …
- `kernel-boot-sandbox_ext` covers `kernel-boot-sandbox_ext.3` and every other index
- `kernel-cfw-debugger` does **not** cover `kernel-cfw-debuggerless`

An underscore continues a snake_case name, so it never separates a site: emit
`.1`, not `_1`.

Pick the granularity a user would want to tick. One declaration per patch method
is usually right — a patch writing four sites that only work together is one
checkbox, because half of it would not boot. Where sites are genuinely
independent, declare them separately: `kernel-*-sandbox_*` is five declarations,
one per MACF hook, because turning one hook off is a sensible thing to want.

**Never let one declaration read as a site of another.**
`No patch identifier is a record-site prefix of another` fails if you do.

## Outcomes

Every selected patch ends each run in one of four ways:

| Outcome | How the patcher says it |
| --- | --- |
| applied | it writes a record (guest half: the step adds the identifier to `live`) |
| already in place | the finder recognised the finished state in the bytes: `patchesInPlace` |
| not needed | a fact read from the firmware or the device: `patchesNotNeeded[id] = "the fact"` (guest half: `notApplicable`) |
| missed | everything else; nothing to do for it |

A miss prints `[!] MISSED <id> in <component>, iOS X on cloudOS Y: the finder did
not match`, is repeated at the end of the command, and stays visible in
`fw patches`. A missed boot-essential patch ends the run before the guest is
written. The rule is `FirmwarePatchOutcome.swift`. A guest step that throws is a
miss too when the guest keeps the patch of an earlier install; the line says so,
and that alone does not end the run.

- Program absent, other device model, a Mac that runs X1 itself: facts. A version
  number is not one, and neither is "the finder found nothing".
- A patch that only one kind of device has a use for gets an entry in
  `FirmwareGuestPatchResolution.deviceRules`, not a check in the installer. A custom
  preset with an older block list selects every new patch on every device.
- Class and selector names of a shared cache are not beside its code: look them up
  with `missingStrings`, which reads every mapping, not with `findStringVMAs`.
- Do not catch a not-found error to print a skip line, and do not return early
  without a mark: say which of the four it is.
- A guest finder that runs as a `cfw` verb returns `FirmwareGuestPatchOutcome`
  and prints its `notNeededLine`; an exit status of 0 alone means the patch is in
  the guest.
- Mark a patch as in place or not needed only where the bytes show it. When
  "patched before" and "shape changed" look the same, leave it missed.

## Version Gates

**New patches must not use `applicability`, nor compare a version in a patcher or
installer.** The type is described here because older declarations still have it;
they are being replaced by finders. Leave it out and it is `.any`. It is a
structured enum, never a string:

```swift
VPhonePatchApplicability(iOSBase: .major(27))                        // every 27.x
VPhonePatchApplicability(iOSBase: .release(major: 26, minor: 0))     // exactly 26.0
VPhonePatchApplicability(cloudOS: .atLeast(major: 26, minor: 4))     // 26.4 and later
VPhonePatchApplicability(iOSBase: .oneOf([.release(major: 26, minor: 0), .major(18)]))
```

`iOSBase` is the iPhone base whose userland is restored into the guest; `cloudOS`
is the release supplying the kernel and boot chain. Only major and minor are
compared, so 18.6.2 satisfies `.major(18)`.

An unreadable version satisfies only `.any`, and a preset cannot widen a gate:
checking a box changes the selection, never the applicability.

A patch that would hit the wrong shape on another release needs a stricter
finder, not a gate. One that most people want off is blocked in the preset.

A kernel patch that makes the kernel suit a newer userland needs a value both
kernels carry. Add its reader to `KernelUserlandInterface`, which runs on the
kernel being patched and on the guest's own, and the comparison to
`KernelGuestNeeds`. Run the reader on every kernel of the table in
`Research/0_binary_patch_comparison/kernels.md` and add a column there.

Do **not** add a boolean flag to `FirmwarePipeline` or a `--force-something` CLI
flag for this. The patches behind `--frida`, `--force-exc-guard` and
`--force-dsc-maxslide` are declarations now, and all three flags are gone.
Adding another is a regression.

## Boot-Essential Patches

Set `bootEssential: true` when the guest does not boot without the patch. This
does not prevent it being turned off — an external set replacing it is a
supported case — but it makes the consequence visible: the resolver reports it in
`droppedBootEssentials`, `fw patch` logs `[!] Boot-essential patches are off:`,
and the Launchpad editor warns before letting it be unticked.

A boot-essential declaration must have a `summary`. The test enforces it: it is
the text someone reads before unticking a box that stops their VM booting.

## Adding a New Patch Set

A set is worth creating when its patches share a reason to be on or off together.
Copy the shape of `FirmwareKernelFridaPatchSet.swift` — it is the smallest one:

```swift
public enum FirmwareMyPatchSet {
    public static let identifier = "com.vphone.patchset.my"

    public static let manifest = VPhonePatchSetManifest(
        identifier: identifier,
        name: "My Patches",
        summary: "One line on what this set is for",
        patches: [ /* declarations */ ],
        requires: ["vphone.kernel.base"],
        provides: ["vphone.my"],
        conflictsWith: [],
        after: ["vphone.kernel.base"],
    )
}
```

Then:

1. Add the manifest to `FirmwarePatchSetCatalog.bundled`.
2. If the set maps to a whole patcher, gate that patcher's construction in
   `FirmwarePipelineComponents.buildComponentList` on `includesSet(...)`. **This
   matters:** a patcher left in place while its set is out of the preset emits
   records nothing declares, and undeclared records apply. Leaving the set out
   has to mean leaving the patcher out.
3. Add the set to both shipped preset plists (both name every set; presets differ
   by their selection, not by which sets they draw on). The one exception is
   `minimal`, which names only the boot chain, research board, device tree and
   restore image sets: it customises the system before the restore, the other
   sets after it.
4. Run the catalogue tests.

### Capabilities, Requires, Conflicts, After

`provides` names capabilities; a set implicitly provides its own identifier.
`requires` must be satisfied by some set in the plan or resolution fails.
`conflictsWith` is enforced **symmetrically** — either side naming the other is a
conflict, so an older set need not be edited to learn about a newer rival. There
is no `Supersedes`: a conflict is an error, not a silent winner. `after` orders
the sets, and a cycle is an error.

Two sets may not declare the same patch identifier. A set that *replaces* another
set's patch gives its version a new identifier, and the preset blocks the
original.

## Writing a Preset

Presets are prewritten and reviewed. Nothing in the tool writes one; a VM records
only which boxes its owner changed, and those compose on top.

`standard` is what every VM gets. Any other preset must be asked for with
`--preset`, which takes a preset name or a path to a preset plist (a value
with a `/` or a `.plist` suffix). A preset given as a file is copied into the
VM as `PatchPreset.plist`, so later steps — root `cfw install` included —
resolve it without the original; naming a preset again removes the copy. Its
identifier may not be a shipped one, nor contain `/` or end in `.plist`. Under
root the file must be a single-link regular file owned by the sudo user.
`fw export-preset` writes such a file from a VM's choice (`<vm>`) or from
`--preset/--block/--allow`, with the overrides folded into the selection as
`VPhonePatchPlan.resolve` composes them; the file's name is its identifier. The shipped presets name every set but the restore image and differ only in their
selection:

```xml
<key>Selection</key>
<dict>
	<key>Kind</key>
	<string>Block</string>
	<key>Patches</key>
	<array>
		<string>kernel-exp-frida_thread_set_state_entitlement_flag</string>
	</array>
</dict>
```

`Kind` is `All`, `Allow` or `Block` — never both lists, because a manifest able to
carry both invites a preset where one silently wins. Use `Block` for "everything
except"; use `Allow` only for a deliberately minimal preset, remembering that a
patch added later will not be in it.

When you add or change a preset plist, mirror it in
`FirmwarePatchSetCatalog` — that Swift copy is what a dev build with no staged
bundle falls back to, and `The shipped preset plists match the built-in copies`
fails if they drift.

### What a VM Records

A VM carries up to four patch records, each with its own writers:

| File | What it says | Written by |
| --- | --- | --- |
| `<vm>/PatchSelection.plist` | what the owner wants: a preset plus the boxes they changed | `fw set-patches`; `vm create` (preset only); `fw patch` (rewrites it with what it ran, `--preset` included) |
| `<vm>/PatchPreset.plist` | the preset, when `--preset` named a file | `vm create`, `fw set-patches`, `fw patch` |
| `<vm>/PatchPlan.plist` | what the last `fw patch` resolved, and what it missed | `fw patch` |
| `<vm>/PatchReceipt.plist` | what is live in the guest and what was missed, part by part | each step that puts patched bytes into the guest |

`fw set-patches` is how a person changes the first:

```zsh
vphone-cli fw set-patches lab --preset extended --block kernel-cfw-debugger
vphone-cli fw set-patches lab                       # back to the preset alone
```

Each run writes the whole record, and only differences survive it — an
identifier the preset already agrees with is dropped, so a later preset revision
still reaches a VM whose boxes were never touched. The Launchpad's patch editor
reads `fw patches --json` and writes through this verb rather than touching a VM
bundle itself. Blocking a boot-essential patch is allowed; it warns on stderr.

A selection reaches the guest only through the step that owns the bytes, which
depends on where the patch lands; changing it on a machine that already exists is
covered in `Research/Firmware/post_creation_patch_changes.md`. In short: the
boot chain follows the plan and reaches the guest only through a restore (OpenAVB
replaces AVPBooter, so no AVPBooter patch applies); guest-side patches follow
the *current* selection, and `cfw install` and `cfw update-environment` apply
them both ways —
on, or reverted when turned off — and record the `Guest` part of the receipt.
`vphone-cli fw patches <vm>` compares all three records.

If your patch targets the guest, make it revertible: back the file up before
the first write (`.bak` beside it) or, for the dyld cache, write through a
`DyldSharedCacheChunkSet` with undo capture so its bytes land in the undo log.
A guest patch with no way back is reported "not revertible" and stays live.

## Out-of-Tree Patch Sets

**Start from `VPhoneExecutable/VPhoneCommand/VPhonePatchSetExample`.** It is a
complete, building set — one iBEC string rewrite — and the loader tests load it,
so it is kept working. Copy the target, change the identifier, replace the patcher.

An external set is a macOS loadable bundle with the `.vphonepatchset` extension:

```
Mine.vphonepatchset/
  Contents/
    Info.plist                 CFBundleExecutable names the binary
    MacOS/Mine                 exports vphone_patch_set_principal
    Resources/Manifest.plist    what the set declares
    _CodeSignature/             written by `vphone-cli patchset import`
```

Build it against the `VPhonePatchKit.framework` the bundle ships — it is built
with library evolution and ships its `.swiftinterface`, so an out-of-tree set
links against the same copy `vphone-cli` loads rather than statically linking a
second disassembler. The target needs
`LD_RUNPATH_SEARCH_PATHS = @executable_path/../Frameworks` so the framework beside
`vphone-cli` is the one that resolves.

Three things make up the code side, and there is nothing else to implement:

```swift
// 1. The entry point. One exported C symbol, copied verbatim.
@_cdecl("vphone_patch_set_principal")
public func makeMyPatchSetPrincipal() -> UnsafeMutableRawPointer {
    VPhonePatchSetPrincipal.export(MyPatchSet())
}

// 2. The principal, asked for one patcher per component the manifest declares
//    an enabled patch for. The inherited default throws for anything else, so a
//    manifest promising a component the code does not handle is a loud error.
public final class MyPatchSet: VPhonePatchSetPrincipal {
    public override func makePatcher(
        for component: VPhoneFirmwareComponent,
        data: Data,
        context: VPhonePatchSetContext,
    ) throws -> any BufferedPatcher {
        guard component == .iBEC else {
            return try super.makePatcher(for: component, data: data, context: context)
        }
        return MyPatcher(data: data, gate: context.gate, verbose: context.verbose)
    }
}

// 3. A BufferedPatcher per component: `patchedData` is how the pipeline reads the
//    bytes back, and `gate` is how a per-VM checkmark reaches your patch sites.
```

Not `NSPrincipalClass`, even though that is the usual way a loadable bundle names
its entry point. PatchKit is built for library evolution, so a subclass of
`VPhonePatchSetPrincipal` has a resilient superclass and its metadata is realized
at first use, not at image load; the class is therefore not registered with the
ObjC runtime when the bundle is mapped, `NSClassFromString` cannot find it, and
`Bundle.principalClass` silently returns whichever class *was* registered. The
exported symbol has none of that.

`context` carries what the plan resolved: `iOSBase` and `cloudOS`, the `gate`, the
preset's `parameters`, and `verbose`. Ask the gate before you write, never after —
a patch whose records are already in the buffer cannot be turned off.

Set `MinimumPatchKitVersion` to the API version you need. A set requiring a newer
PatchKit than the bundle has is refused with a readable error instead of failing
in the dynamic loader.

Then import it, which is also what signs it:

```zsh
vphone-cli patchset import ./Mine.vphonepatchset   # copies into ~/.vphone/patchsets, ad hoc signs
vphone-cli patchset list                           # and says whether it still matches the import
```

A set straight out of Xcode is *linker* ad hoc signed: the Mach-O has a signature
but the bundle seals no resources, so `codesign --verify` rejects it. Import runs
one `codesign --force --sign -` pass over the bundle, which is what fixes that.
The signature is re-checked from disk at every load, so a set edited afterwards
stops loading until it is imported again.

A preset references one by identifier *and* path:

```xml
<dict>
	<key>Kind</key><string>External</string>
	<key>Identifier</key><string>com.example.patchset.mine</string>
	<key>Path</key><string>/path/to/Mine.vphonepatchset</string>
</dict>
```

Both are required: the manifest found at that path must declare that identifier,
or replacing the file would silently change which patches a preset applies.

Such a preset goes in `~/.vphone/patches_presets/`, not in the bundle: shipped
presets live in a sealed bundle and never reference anything outside it. A user
preset cannot claim an identifier a shipped one already has, so nothing can
redefine `standard`.

**A loaded set patches the boot chain only.** Every declared patch must target a
firmware component; a guest-side target is refused at import, because the guest
half of an install is the privileged step and loads no external set at all.

**Security boundary.** Root `cfw install` loads bundled sets only. An external
set reaches a privileged run only after the Launchpad helper has imported it and
pinned its cdhash. Unsigned or invalidly signed sets are ad hoc re-signed at
import, not at load. Do not add a path that lets root open an arbitrary file.

The honest limit: a loaded set is code in the patching process. The gate is what
makes its patches selectable, and a patcher that ignores the gate applies anyway.
What does hold is the signature check at load and the rule above.

## Checking Your Work

```zsh
# Build
xcodebuild -workspace VPhone.xcworkspace -scheme VPhoneCommand -configuration Debug \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/XcodeCommand build

# What the catalogue now says
vphone-cli fw patches                 # for a person
vphone-cli fw patches --json          # what the Launchpad editor reads

# The model and catalogue tests
xcodebuild -workspace VPhone.xcworkspace -scheme FirmwarePatcherTests -configuration Debug \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/XcodeCommand test-without-building
```

The suites that must pass: `Version requirements`, `Patch selection`,
`Patch declarations`, `Plan resolution`, `Patch gate`,
`Bundled patch set catalogue`. Reference-fixture suites fail on machines without
`ipsws/ref_extract`; that is an environment gap, not a regression.

Then verify byte-identity for anything you did not intend to change. Patching the
same firmware with the same preset must produce the same bytes, and `standard`
must keep producing what it produced before your change unless changing that was
the point.

Finally: **for any change applying new patches, update
`Research/0_binary_patch_comparison.md`:** add a section to the page of its
subject in `Research/0_binary_patch_comparison/`. That is a standing rule in `AGENTS.md`,
and a new declaration with no research note is an incomplete change.
