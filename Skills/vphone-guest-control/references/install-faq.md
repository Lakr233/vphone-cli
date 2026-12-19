# Install problems seen in issues

These come from the repository's issue tracker (`Lakr233/vphone-cli`). Each
entry gives the symptom the user reports, the cause, and the fix. Match on the
symptom and apply the fix. Issue numbers are for `gh issue view <n>`.

## Contents

- Launchpad will not open, or Developer Tools access keeps switching off
- Host checks fail
- The host cannot run vphone at all
- Creating a machine
- After the machine exists

## Launchpad will not open, or Developer Tools access keeps switching off

**"vphone-launchpad is damaged and can't be opened"** (#527). The user
downloaded a Launchpad zip that is not notarized. Download
`vphone-launchpad-<version>-notarized.zip` for a notarized version of the same
series as the bundle they want (the list is in
`Documents/en/get-started/downloads.md`). The plain zip can be opened once via
System Settings > Privacy & Security > **Open Anyway**, but see the next entry
before recommending it.

**Developer Tools access turns itself off again after the user enables it**
(#540, also "Failed to get developer tools access" on macOS 27). Cause: macOS's
privacy database still holds a Developer Tools entry for `com.vphone.launchpad`
pinned to the code signature of an **earlier build**, typically an ad hoc
signed copy from the plain zip or a self-build. On every launch the system
compares that entry with the notarized app, sees a mismatch and revokes the
grant. Flipping the switch changes only whether access is allowed, not the
stale requirement. Fix:

```sh
tccutil reset DeveloperTool com.vphone.launchpad
```

then open Launchpad, choose **Open Settings**, turn the switch on for
vphone-launchpad, and switch back to Launchpad; Host Setup checks again.
Prevent a repeat by installing only the `-notarized` zip. Mixing the plain and
the notarized zip, or a local build and a release, recreates the problem. A
user on an ad hoc build must reset after every switch. `status` →
`developerTools` shows the result.

## Host checks fail

| Symptom | Cause and fix |
| --- | --- |
| `csrutil: invalid command` for `allow-research-guests` (#226, also "does it work on Intel / hackintosh", #227, #253) | From 3.0 the default backend needs no `csrutil` step; only PV=3 (`--backend pv3`) needs Research Guests. Check the spelling first. If it is right, the Mac is not Apple silicon: there is no workaround, vphone needs an Apple silicon Mac (M3 or newer for the default backend) on macOS 15.2 or newer |
| Host preflight says "This computer has several macOS installations … Pick a macOS installation" (#503, #511) | Dual-boot or an extra macOS volume. Fixed by PR #512; update Launchpad and the bundle within the series |
| `vphone-vm` is killed before a window opens (`zsh: killed`) | Only on PV=3 (`--backend pv3`); the default `vphone-hv` needs no AMFI admission. AMFI refused the entitled `vphone-vm`; `vphone-cli` itself is unentitled. `vphone-cli host preflight --backend pv3` prints the exact `vphone-escalator allow` command. If SIP is on, the user needs the relaxation from `Documents/en/get-started/legacy-sip-host-setup.md` (Option A keeps SIP enabled with only debugging restrictions off; Option B disables SIP and AMFI). Do not suggest `csrutil disable` as a first step |
| "Can I keep SIP on?" (#445) | Yes. From 3.0 SIP stays fully enabled with the default backend, `vphone-hv`, and nothing changes in Recovery. Only PV=3 needs `csrutil enable --without debug` plus `csrutil allow-research-guests enable` in Recovery and the `vphone-escalator` allowlist |

## The host cannot run vphone at all

- Running inside another macOS VM or Parallels (#166) is not supported; the
  guests need physical Apple silicon.
- M1 and M2 Macs are not tested with the default backend. Say so instead of
  promising that they work.
- 1.x machines (#483, #495) do not start in 2.x and there is no in-place
  upgrade. Create a new machine and do not follow 1.x instructions.
- Machines created by 2.x boot in 3.0 with `vphone-hv`. Templates are kept per
  series, so the first 3.0 creation for each device and iOS version builds a
  new template.

## Creating a machine

| Symptom | Cause and fix |
| --- | --- |
| Creation fails at restore or first boot | [troubleshooting](troubleshooting.md) ("Creating a machine"), `vm log --kind create` |

## After the machine exists

| Symptom | Cause and fix |
| --- | --- |
| Irisin cannot install `openssh` (#528) | `launchctl` and the other base packages are missing. Install `owngoal-bootstrap-vphone` with Bootstrap Install ([guest-layout](guest-layout.md)) |
| ssh fails on roothide, `sudo` does not work (#502, #519, #520) | Missing bootstrap base items or loader links. See [guest-layout](guest-layout.md) and `Research/Guest/roothide_bootstrap_base.md` |
| An app is killed by `EXC_GUARD` (#291) | `Documents/en/help/troubleshooting.md` |
