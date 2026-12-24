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
| `csrutil: invalid command` for `allow-research-guests` (#226, also "does it work on Intel / hackintosh", #227, #253) | 3.0 needs no `csrutil` step. That command comes from 2.x instructions, which 3.x replaces. Check the spelling first. If it is right, the Mac is not Apple silicon: there is no workaround, vphone needs an Apple silicon Mac (M3 or newer for 3.0 and 3.1, M2 or newer for 3.2, any from 3.3.0) on macOS 15.2 or newer |
| "Can I keep SIP on?" (#445) | Yes. From 3.0 SIP stays fully enabled and nothing changes in Recovery. M1 needs 3.3.0 or newer for this; 2.x needs SIP relaxed as that release's manual says |

## The host cannot run vphone at all

- Running inside another macOS VM or Parallels (#166) is not supported; the
  guests need physical Apple silicon.
- 3.x before 3.3.0 refuses to start on M1 (3.0 and 3.1 also refuse M2). Install
  the newest release instead; point the owner to `Documents/en/get-started/downloads.md`.
- 1.x machines (#483, #495) do not start in 2.x and there is no in-place
  upgrade. Create a new machine and do not follow 1.x instructions.
- Machines created by an older series, 2.x included, boot in the current one
  once rebound: Launchpad refuses to start a machine still bound to a bundle of
  another series ("Requires VPhone.bundle X.Y.x"). With the user's consent, run
  `vm set-bundle <name> <X.Y.z> --update-environment` on the stopped machine.
  Templates made with 2.9 or later are upgraded at the next creation from 3.4
  on. Up to 3.3 they are kept per series, so the first creation for each device
  and iOS version after a series change builds a new one.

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
