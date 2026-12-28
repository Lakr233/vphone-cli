# vphone-cli

Virtual iPhone boot tool for PCC research VMs on Apple's public Hypervisor.framework, with SIP fully enabled.

## Quick Reference

- **Build:** `xcodebuild -workspace VPhone.xcworkspace -scheme VPhone -configuration Debug -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/XcodeBundle build`
- **Test:** Run the Xcode test schemes in their owning projects. The `VPhone` build validates the finished bundle.
- **Boot (GUI):** `vphone-cli vm launch <name>`
- **Boot (detached):** `vphone-cli vm launch <name> --detach [--timeout <s>]` returns 0 once vphoned answers. Log: `~/Library/Logs/vphone-launchpad/<name>.log`, or `<name>-<digest>.log` for a machine outside the default library (`VPHONE_LIBRARY_ROOT`, else `~/.vphone/machines`, e.g. a Host Setup library). Exit 1 if the VM exits; on panic or timeout it keeps running (`vphone-cli vm stop <name>`).
- **Boot (DFU):** `vphone-cli vm launch <name> --dfu`
- **Restore:** `vphone-cli restore` runs in process over the vendored recovery and restore C modules in `VPhoneExecutable/VPhoneCommand/VPhoneRestore`.
- **Platform:** macOS 26+ on a physical Apple Silicon Mac (tested and supported; issues on macOS versions older than 26 are not supported). Every guest runs in `vphone-hv`, which carries only the public `com.apple.security.hypervisor` entitlement, so SIP stays fully enabled and no host security setting changes. There is one configuration and no backend switch. See `Documents/en/get-started/host-setup.md`.
- **Language:** Swift 6.0 in handwritten Xcode projects, private APIs via [Dynamic](https://github.com/mhdhejazi/Dynamic).
- **Dependencies:** Host and guest SwiftPM packages resolve dependencies by URL and version; `Package.resolved` pins the full graphs. There are no git submodules. **No Python anywhere, and no Homebrew package at runtime** — see Tiers below.
- **Installing an app on a guest: not `devicectl`, unless the guest is attached.** Under `vphone-hv` the guest's USB is emulated in user space and never reaches the Mac's kernel, so CoreDevice sees a guest only while a USB/IP client has it attached (`vphone-cli vm usbip`, `Documents/en/machines/xcode-and-finder.md`); then `devicectl` pairs, installs and launches. While attached, the per-machine usbmuxd reports the guest as detached. To go through installd (the path Xcode takes, and the only one that exercises the install-gate hooks), use `USBMUXD_SOCKET_ADDRESS=UNIX:<vm>/vphone-usbmuxd.sock ideviceinstaller -u <UDID> install <ipa>`: the guest is on that per-machine usbmuxd (`vphone-cli vm info` prints it), not the Mac's. vphoned's `apps.install` bypasses installd — it re-signs and places the bundle itself — so it proves nothing about installd. Launch with the `apps.launch` RPC.
- **Tiers.** The build machine may use Xcode and build tools. The shipped `VPhone.bundle` must use only system libraries and its own contents at runtime. Guest components run inside the VM. `Build/ValidateBundle.sh` checks bundle admission as part of the `VPhone` build.

## Workflow Rules

- Track plan, progress, assumptions, blockers, and next actions in commit history, code comments when warranted, and current research docs. Do not keep a `TODO.md`; ignore a local one.
- Tests and releases depend on guests with iOS 26 and 27 (and the watchOS, tvOS, visionOS, HomeView and HomePod releases beside them). Faults on iOS 18 may stay; iOS 16 and 17 are not supported. One machine per kind of device is enough (iPhone, iPhone Duo, iPad, Apple Watch, Apple TV, Apple Vision Pro, HomePod, HomeView).
- Only upgrades are supported. Do not test or repair going back to an older version.

For any changes applying new patches, also update Research/0_binary_patch_comparison.md. Dont forget this.

## Local Skills

- If working on kernel analysis, symbolication lookups, or kernel patch reasoning, read `Skills/kernel-analysis-vphone600/SKILL.md` first.
- Use this skill as the default procedure for `vphone600` kernel work.
- If adding or changing a patch, a patch set, or a preset, read `Skills/authoring-patch-sets/SKILL.md` first. Every patch is declared in a patch set and selected by a preset; a patch in no manifest cannot be turned off and warns on every run.

## Firmware Mode

The public CLI exposes only JB: `vphone-cli fw patch` and `vphone-cli cfw install`.
The guest contains vphoned and required system patches; package-manager
bootstrap and first-boot installation are outside this project. Do not add
another public variant.

See `Research/` for detailed firmware pipeline, component origins, patch breakdowns, and boot flow documentation.

## Architecture

`VPhone.xcworkspace` contains handwritten Xcode projects. Do not introduce project generators, SwiftPM app targets, recovered references, or linked source folders. Source folders should carry the owning project or target name.

- `VPhoneExecutable/VPhoneVirtualization`: `VPhone.bundle`, `vphone-hv` (the VM and window process, `HypervisorProcess/` linked with `libvphone_hv.a`), and `VPhoneVirtualMachineKit`. The bundle is the distributable output and has no app launcher.
- `VPhoneHypervisor`: the `Hypervisor.framework` VMM in C and Objective-C. The bundle build runs its Makefile for `libvphone_hv.a`; the same Makefile builds a standalone `vphone-hv`.
- `VPhoneExecutable/VPhoneCommand`: `vphone-cli`, firmware patcher, signer, and command tests.
- `VPhoneExecutable/VPhoneCommand/VPhoneRestore`: native restore code and tests.
- `VPhoneKit`: shared core, archive, and external access kits with their tests, and `VPhoneInterfaceKit`, the AppKit forms, tables, controls, toolbars and sheets that the VM windows and Launchpad build on. It has no strings of its own: callers pass localized text.
- `VPhoneDaemon`: guest `vphoned`, native operations, and daemon configuration.
- `VPhoneGuestComponents`: guest dylibs built by Makefile from the bundle build phase.
- `VPhoneWebsite`: the documentation site at https://lakr233.github.io/vphone-cli/ (Rspress, Node at build time only). `scripts/sync-docs.mjs` generates it from the repository: the user manual in `Documents/<lang>/` (`en`, `zh`, `ja`, `ko`; one identical tree per language, English is the source, the section tables of each `Documents/<lang>/README.md` are its sidebar) and the research notes in `Research/`, served untranslated under `/research/`. A manual page added or changed in English needs the same change in every translation. The root `README.md` stays short (header, screenshot, agent install prompt, acknowledgements, license) and points to the site. `.github/workflows/website.yml` builds it and deploys GitHub Pages from main.
- `VPhoneLaunchpad`: `vphone-launchpad.app`, the workstation app that downloads and manages `VPhone.bundle` releases and drives each VM through the `vphone-cli` of the Core Bundle that machine is bound to (`launchpad.json` in the machine folder; the default bundle only seeds new machines and library-wide commands), plus its SMJobBless helper `com.vphone.launchpad.helper`, `vphone-launchpad-cli`, a stateless client of the running app over a same-user Unix socket (`Documents/en/launchpad/launchpad-cli.md`; use it to install and test a local `VPhone.bundle` build), and `vphone-launchpad-launcher`, the responsible process for each VM it starts. Shipped separately from the bundle. Settings live only in `VPhoneLaunchpad/Configuration/*.xcconfig`; the pbxproj holds none.

The `VPhone` scheme puts host programs in `VPhone.bundle/Contents/MacOS` and everything installed into the guest (vphoned, guest dylibs, their plists) in `Contents/Resources/guest-resources`. Xcode targets have `CODE_SIGNING_ALLOWED=NO`; the bundle build phase signs each binary ad hoc with only its own entitlements, then seals the outer bundle. `VPhoneHypervisor/entitlements.plist` (`com.apple.security.hypervisor` only) belongs to `vphone-hv`; `VPhoneDaemon.entitlements` belongs to `vphoned`. No host program in the bundle has a private entitlement.

### Key Patterns

- Every DFU restore boots **OpenAVB**, not Apple's AVPBooter. A normal boot runs no ROM, LLB or iBoot: `vphone-hv` loads SPTM, TXM, the kernelcache, the device tree and the trust cache staged from Preboot (`vphone_hv_boot_load_direct_fw`) and does what iBoot does with the guest's NVRAM (`Research/Host/guest_nvram.md`). The ROM is `VPhone.bundle/Contents/Resources/OpenAVB/OpenAVB.bin`, checked in prebuilt under `VPhoneExecutable/VPhoneVirtualization/Resources/OpenAVB/` from a pinned OpenAVB commit plus any patches in `patches/` beside it (none at present). Rebuild or check it only with `Build/UpdateOpenAVB.sh` (Homebrew LLVM/LLD, outside the repo). `fw patch` skips AVPBooter on an OpenAVB machine; `vphone-cli restore` uploads the iBSS identity first (`MobileRestoreCore/Recovery/openavb.c`). There is no ROM choice: `vphone-hv` resolves the bundle's OpenAVB for DFU, and a machine that 2.x set to Apple's ROM gets the bundled ROMs installed into its folder. See `Research/Firmware/openavb_boot_rom.md`.
- Every machine starts the SEP from **OpenSEP**, not Apple's AVPSEPBooter: `VPhone.bundle/Contents/Resources/OpenSEP/OpenSEP.bin`, checked in prebuilt under `VPhoneExecutable/VPhoneVirtualization/Resources/OpenSEP/` from a pinned OpenSEP commit (`vresearch1` platform) plus any patches in `patches/` beside it. Rebuild or check it only with `Build/UpdateOpenSEP.sh`. OpenSEP is not patched. See `Research/Firmware/opensep_sep_rom.md`.

- `vphone-cli` is the unentitled entry point. `VPhoneGuestLaunchPlanner` resolves `vphone-hv` beside the running executable and checks its `com.apple.security.hypervisor` entitlement. It never obtains root itself. Root authorization belongs to the user or to `vphone-launchpad`; neither `vphone-cli` nor the bundle has an SMJobBless or sudo password flow.
- `vphone-launchpad` has no private entitlements. `SignLaunchpad.sh` gives its main executable two hardened-runtime resource entitlements, microphone (`com.apple.security.device.audio-input`) and location (`com.apple.security.personal-information.location`), from `VPhoneLaunchpad/Resources/VPhoneLaunchpad.entitlements`; its helper, CLI and launcher have none. It asks for Developer Tools access (`EPDeveloperTool`) and adds an `EPExecutionPolicy` exception for each installed bundle. `EPDeveloperTool.authorizationStatus` keeps the value the process launched with, while syspolicyd checks the live grant on every exception request, so Host Setup judges access by asking for an exception for Launchpad's own executable; a grant or a revocation in Settings applies without a relaunch. Its helper is the only root surface: it installs verified releases into the root-owned store `/Library/Application Support/vphone-launchpad/Bundles`, runs `cfw install` and the other root firmware steps from that store after rechecking the recorded cdhash, and runs that store bundle's `vphone-cli vm leases --release-orphans` for the caller's own library folders. There is no generic command verb. Launchpad starts `vm launch` detached (own session, responsibility disclaimed) through `vphone-launchpad-launcher` in its `Contents/MacOS`, which starts `vphone-cli` as an ordinary child and stays until it exits, forwarding stop signals and exiting the same way. The launcher is therefore the responsible process for `vphone-hv`. As a tool in the app's `Contents/MacOS` it is attributed to the app, so privacy prompts, usage descriptions and grants (microphone, location) are the app's, asked once for its Developer ID signature instead of for each ad hoc signed bundle build; under the hardened runtime macOS refuses them without asking unless the app carries the matching entitlement. It refuses anything but `vm launch` of a `vphone-cli` in the root-owned store (`VPhoneLaunchpadLauncherPolicy`); without the launcher, Launchpad starts `vphone-cli` directly. Nothing is signed at build time: `VPhoneLaunchpad/Build/SignLaunchpad.sh` signs afterwards, and the team comes from the gitignored `Configuration/Developer.xcconfig`. Never commit a team ID.
- Launchpad connects a running guest to the Mac over USB with usbip-macos, an app by another developer (`VPhoneLaunchpad/VPhoneLaunchpad/USBConnection`). It has no license: never add the binary to the repository, `VPhone.bundle` or a release, never sign it again, and copy no code from it. Launchpad downloads the one release pinned in `VPhoneUSBClientRelease` (`VPhoneKit/VPhoneCoreKit/Process/VPhoneUSBClient.swift`) after the user agrees, checks digest, signature, notarization and entitlements, and checks the app again before every start and its process before it runs. `vphone-hv` starts the same client for a host link (`VPhoneHostLinkClient`): it never downloads it, takes only a copy where Launchpad installs it or in Applications, and makes the same checks with `VPhoneUSBClientCheck`. To move to a newer release, test it with a guest, then change version, size, SHA-256 and the code hash of each architecture together. `VPhoneLaunchpad/Tests/USBClientTests.sh` covers every refused case.
- Launchpad replaces itself with a newer release (`VPhoneLaunchpad/VPhoneLaunchpad/Update`), and looks for one only when the user chooses Check for Updates…: add no check at launch or on a timer. It takes only `vphone-launchpad-<version>-notarized.zip`, whose name `release.yml` and the owner's notarization must keep, checks GitHub's SHA-256, and requires a notarized app signed with the Developer ID of the running copy. The team is read from that copy's own signature, so none is in the source. `VPhoneLaunchpad/Tests/UpdateTests.sh` updates one real release to another and covers the refused cases.
- Launchpad and `VPhone.bundle` match by series, the first two numbers of the version: Launchpad 3.0.4 works with any `VPhone.bundle` 3.0.x, and the reverse, and with no other series, older or newer. `VPhoneLaunchpadNames.isCompatibleBundleVersion` (`VPhoneLaunchpad/VPhoneLaunchpadShared/VPhoneLaunchpadBundleStore.swift`) enforces this against Launchpad's own `MARKETING_VERSION`, so there is no separate minimum to raise. Patch releases within a series must stay interchangeable in both directions. A change to anything Launchpad relies on in the bundle (`vphone-cli` arguments or output, the bundle layout or receipt) starts a new series: bump the minor or major version of both. A release changes three version numbers: `CFBundleShortVersionString` and `CFBundleVersion` (+1) in `VPhoneExecutable/VPhoneVirtualization/Resources/Info.plist`, and `MARKETING_VERSION` in `VPhoneLaunchpad/Configuration/Version.xcconfig` (plus `CURRENT_PROJECT_VERSION` there when the helper changed). Launchpads up to 2.21 only check a minimum and list newer series; `Documents/en/get-started/downloads.md` states the rule to users.
- Host VM artifacts, caches, and archives created by vphone use mode `0777` for workstation access. The exception is `PairRecords/*` in a machine folder: these files hold private keys, stay `0600`, and are left out of clones, templates and exports. Symlinks are not followed when changing permissions. Guest filesystem modes inside `Disk.img` remain unchanged.
- `VPhoneRestore` runs in the CLI process over vendored libirecovery and idevicerestore. No Python or runtime Homebrew dependency is allowed.
- The VM process owns AppKit windows and the guest control connection. `vphoned` serves HTTP and WebSocket over VSOCK 1339, with camera data on 1338.
- The guest HTTP client, menus, file browser, IPA installation, and screen recorder live in `VPhoneVirtualMachineKit`.

---

## Coding Conventions

### Swift

- **Language:** Swift 6.0 (strict concurrency).
- **Style:** Pragmatic, minimal. No unnecessary abstractions.
- **Sections:** Use `// MARK: -` to organize code within files.
- **Access control:** Default (internal). Only mark `private` when needed for clarity.
- **Concurrency:** `@MainActor` for VM and UI classes. `nonisolated` delegate methods use `MainActor.isolated {}` to hop back safely.
- **Naming:** Types are `VPhone`-prefixed. Match Apple framework conventions.
- **Private APIs:** Use `Dynamic()` for runtime method dispatch.
- **NSWindow `isReleasedWhenClosed`:** Always set `window.isReleasedWhenClosed = false` for programmatically created windows managed by an `NSWindowController`. The default `true` causes `objc_release` crashes on dangling pointers during CA transaction commit.

### Shell Scripts

- Use `zsh` with `set -euo pipefail`.
- Scripts resolve their own directory via `${0:a:h}` or `$(cd "$(dirname "$0")" && pwd)`.

### Patchers

Every patcher is Swift, in `VPhoneExecutable/VPhoneCommand/FirmwarePatcher`.
The public firmware mode is JB; the CFW/DSC patchers are `vphone-cli cfw <verb>`.

- Disassembly is Capstone via `ARM64Disassembler` (the `libcapstone-spm` package). Assembly is `ARM64Encoder` plus the pre-encoded constants in `ARM64` (`ARM64Constants.swift`), such as `ARM64.nop` and `ARM64.movW0_0`. IM4P containers go through `IM4PHandler` (the `libimg4-spm` package).
- Dynamic pattern finding (string anchors, ADRP+ADD xrefs, BL frequency) — no hardcoded offsets.
- A patch is located by meaning, never by release or build: no version gate on a new patch. It is on when its site is found; a site not found on a new release is a fault of the finder, and the finder gets repaired.
- No miss is silent. Every selected patch is applied, already in place, not needed for a fact read from the firmware or the device, or MISSED (`FirmwarePatchOutcome.swift`). A missed boot-essential patch ends the run before the guest is written.
- Each patch logged with offset and before/after state.
- No interpreter or runtime native-library repair: the `VPhone` Xcode scheme builds the complete bundle.

### Python

There is none, and adding any is a regression: no `.py` files, no Python heredoc
in a shell script, no `python3` at runtime. `git ls-files '*.py'` must return
nothing.

A patch, a probe, a format reader or a device protocol belongs in Swift, where it
is built, signed, gated by `Build/ValidateBundle.sh` and tested with everything
else. An interpreter would add a provisioning step, a silent system-`python3`
fallback, and a dependency closure `Build/ValidateBundle.sh` cannot see.

### Kernel patcher guardrails

- For kernel patchers, never hardcode file offsets, virtual addresses, or preassembled instruction bytes inside patch logic, and never decide by a kernel's version. A finder that returns without a record says why in `patchesInPlace` or `patchesNotNeeded`, or the patch counts as missed.
- All instruction matching must be derived from Capstone decode results (mnemonic / operands / control-flow), not exact operand-string text when a semantic operand check is possible. `ARM64Disassembler` is the only decoder — match on the decoded mnemonic and operand detail, never on a formatted operand string.
- All replacement instruction bytes must come from Keystone-backed helpers already used by the project: `ARM64Encoder.encode*` and the `ARM64` constants, which were generated by keystone-engine, verified by Capstone round-trip, and are asserted word for word against keystone in `VPhoneExecutable/VPhoneCommand/FirmwarePatcherTests/Core/ARM64EncoderTests.swift`. Never write a literal instruction word at a patch site. A new instruction means a new encoder plus its keystone-checked test case, not a raw `Data`. Keystone is deliberately **not** a project dependency: nothing at runtime or in the test suite calls it, and the expected words are frozen constants. To derive a new one, stand keystone up in a throwaway environment **outside this repository** (`brew install keystone`, plus `keystone-engine` in a scratch interpreter somewhere under `/tmp`) and run the one-liner in that test file's header against it. There is no dependency list here to add it to and no environment here to install it into; creating either is the regression the "Python" section above forbids. Do not invent an expected word without checking it.
- Prefer source-backed semantic anchors: in-image symbol lookup, string xrefs, local call-flow, and XNU correlation. Do not depend on repo-exported per-kernel symbol dumps at runtime.
- When retargeting a patch, write the reveal procedure and validation steps into the relevant research doc or commit notes before handing off for testing.
- For `patchBsdInitRootvp` (`Kernel/BasePatches/Startup/KernelPatchBsdInit.swift`, described in the research docs as `patch_bsd_init_auth`) specifically, the allowed reveal flow is: recover `bsd_init` -> locate rootvp panic block -> find the unique in-function `call` -> `cbnz w0/x0, panic` -> `bl imageboot_needed` site -> patch the branch gate only.

## Build & Sign

The VM process, `vphone-hv`, needs only the public `com.apple.security.hypervisor` entitlement. Build the `VPhone` scheme in Xcode; its final build phase ad hoc signs each child and seals `VPhone.bundle`. `swift build` alone does not produce the distributable bundle.

For local Debug builds use `zsh scripts/build-bundle.zsh [<DerivedData folder>]`: all worktrees share compiled objects and package checkouts in `~/Library/Caches/vphone-cli`, so a new worktree does not build from zero. Never run two of these at once on one Mac, they would change the same package folder. The script is for bundles, not for test runs: its prefix mapping changes `#filePath`, and tests that read repository files through it fail.

## Design System

- **Audience:** Security researchers. Terminal-adjacent workflow.
- **Feel:** Research instrument — precise, informative, no decoration.
- **Palette:** Dark neutral (`#1a1a1a` bg), status green/amber/red/blue accents.
- **Typography:** System monospace (SF Mono / Menlo) for UI and log output.
- **Depth:** Flat with 1px borders (`#333333`). No shadows.
- **Spacing:** 8px base unit, 12px component padding, 16px section gaps.

All Mac windows are AppKit, built from the parts in `VPhoneInterfaceKit`; no Mac target imports SwiftUI, and `Build/ValidateBundle.sh` checks it.

`vphone-launchpad` is the exception to the look above: it is a native Mac app. It uses system controls, grouped forms (`VPhoneFormView`), tables, SF Symbols, toolbar buttons for page actions, and the system appearance. Monospace is only for command text and logs.

A form or sheet keeps its height while it is on screen: a row without a value shows a placeholder, one that does not apply is dimmed (`isEnabled`), a problem takes the footer's kept lines (`footerLines`, `message`), pages share one height, and lists scroll in a room of their own. Say a thing once, show no line of command output, and keep small text to one sentence that prevents a mistake or a loss. `VPhoneLaunchpad/Tests/FormHeightTests.sh` takes the forms through their states in every language and fails when one changes height; add a new form or state there.

## Pull Requests

- Every pull request must fill in `.github/pull_request_template.md`, including `## AI assistance` and a complete `## Self Agent Review Report` covering all three review stages (**Stage 1: Requirement**, **Stage 2: Implementation approach**, **Stage 3: Code & Verification**) following `.github/prompts/auto-code-review.md`.
- `.github/workflows/pr-hygiene.yml` enforces the presence and non-placeholder content of `## Self Agent Review Report` and `## AI assistance`, runs `.github/scripts/*.test.cjs`, and checks that no `.py` files are tracked.
- `.github/workflows/pr-review.yml` runs the automated three-stage Codex review (`vphone Bot`) against the default branch's policy without executing PR code.

