# Building and finding templates

How to finish a VM as a template by hand, how to ask which template a `vm create` would use, and how Launchpad builds templates. Read [Templates](templates.md) first for what a template is and what its key covers.

## Finish a VM as a template

To turn a VM into a template straight after creating it, stop it, trim it, give it the setup boot, and adopt it. This is what Launchpad does for a template it has to build:

```sh
vphone-cli vm stop phone-src
vphone-cli vm template trim phone-src --tier standard   # offline, no root; frees nothing until the setup boot
vphone-cli vm template setup phone-src        # headless; --window to watch, slimming switches as for vm create
vphone-cli vm template adopt phone-src --iphone-source … --cloudos-source …   # key from its records; the sources are recorded
vphone-cli vm create phone-d --template <id> --skip-first-boot
```

### vm template setup

- Refuses a running VM and a frozen template.
- Trims nothing itself: it keeps the tier `vm template trim` recorded, and refuses a `--trim` that names another tier.
- On a VM, it reports an app vphoned would not remove and leaves it out of the recorded steps, so the adopted key says what was really done.
- `--strict` makes it fail instead; it records nothing, and you can run the setup boot again. Use it when the VM is to be adopted with `--expect` under the key `vm template find` gave for the same switches.
- Given a `.building-…` name from `vm template list` (a `vm create` whose setup boot failed), it sets the build up to its key, which fixes the slimming, runs the offline trim first if the build stopped before it, and freezes it on success.

### vm template adopt

| Option | Effect |
| --- | --- |
| `--iphone-source`, `--cloudos-source` | Record the IPSWs the VM was created from in its `Template.plist`, as a `vm create` that builds a template does. |
| `--json` | Print the new template as `vm template show --json` does. |
| `--expect <id>` | Refuse, and leave the VM where it is, unless its records give the template identifier `<id>`: the `id` that `vm template find` printed for the options the VM was built with. |
| `--replace-stale` | Atomically replace an existing stale template at the same key via `RENAME_SWAP` once the new template is frozen (refuses if the existing template is current, unreadable, or built with a newer bundle). |

Use `--expect` whenever a template must be found again later. Without it, a VM whose setup boot fell short (an app it could not remove) would be saved under another key, and every later `vm create` with those options would miss it and build another template.

The refusal names the fields that differ when it can work out the expected key, which it can when a template or build in the library has it or when only the slimming differs. Otherwise it prints the VM's own key to compare. With `--json` the refusal is also printed to stdout, and the command exits with status 1:

```text
{"adopted": false, "error": "unexpected_template", "id": …, "expected": …, "differences": […], …}
```

## Finding a template

`vm template find` answers which template a `vm create` with the same options would clone from, without downloading, restoring or changing anything:

```sh
vphone-cli vm template find --iphone-source … --cloudos-source … [--device …] [--preset …] [--disk-size …] [--block <id>] [--allow <id>] [slimming switches] --json
```

It works out the key as `vm create` does. The builds come from the IPSWs when they are local files or already in the IPSW cache, and otherwise from a template whose record names the same two sources, so the key still resolves after the IPSWs are deleted, local ones included. `--block` and `--allow` are per-patch overrides as `fw set-patches` records them.

| JSON field | Meaning |
| --- | --- |
| `resolved` | Whether the key could be worked out |
| `resolvedBy` | `ipsw` or `template` |
| `id` | The template identifier |
| `summary` | The key summary |
| `key` | The full key |
| `template` | The matching template at `id` as `vm template show --json` prints it, current or stale (`null` when no template exists at `id`) |
| `upgradeCandidate` | An older-format template (for example format 2) that upgrades offline to `id` when no template exists at `id` yet |
| `usable` | It exists and is current |
| `building` | A create holds its build lock |
| `reason` | Why the key is unresolved, when it is |

## In Launchpad

Launchpad 2.9 and later create machines from templates by default.

### New Machine

New Machine opens on a short page: the name, and the device and iOS version from the firmware catalog. A row below them sums up the rest and opens **Advanced Options**, six pages:

- hardware and network;
- whether the machine comes from a template;
- slimming: the trim tier and kept languages, the service profile, and which system apps go;
- the Core Bundle, cloudOS and custom IPSWs;
- patches and the package environment;
- the restore files.

The row counts the settings that differ from the defaults, and the line below it names what stops **Create**. Turning off **Use Template** restores the machine on its own, as `--no-template` does, with keys of its own and without slimming. Apple Account is not offered: the guest refuses its sign-in either way, so Launchpad passes `--accounts-off` whenever the service profile is trimmed.

### Firmware that rebuilds the kernelcache

Under **Firmware**, a release that also runs on its own cloudOS (`fw catalog`'s third column) offers that cloudOS beside the recommended one. The creation then builds the kernelcache mix as you, linked by the kmutil the release's kernelcache was built with (see [Firmware preparation](../firmware/firmware-preparation.md#the-kmutil-that-links-the-mix)).

The iPhone XS Max runs iOS 18.1 to 18.7.2, each on its own release's cloudOS, with no template and the Minimal preset by default; Standard works as well (checked on 18.6). Its pairings always rebuild the kernelcache, on any macOS, with the kmutil of macOS 15.

### How the creation uses templates

The creation runs `vm template find` first.

- When `find` reports an upgradable template (`template.canUpgrade` or `upgradeCandidate`), Launchpad runs `vm template upgrade <id> --json` offline and clones from the upgraded template. If the offline upgrade fails, it warns and falls back to cloning the existing usable template or rebuilding a replacement.
- When a current template matches and needs no upgrade, it clones the machine (`vm create --template <id> --skip-first-boot`) and boots it.
- When none does (or an unupgradably stale template occupies the key), it builds the template in a temporary machine of the same library, named `template-` and eight hex digits — leaving any existing stale template intact until the new one finishes. It runs the usual steps (restore, then `cfw install` through the helper), then `vm template trim`, the headless `vm template setup --strict`, and `vm template adopt --iphone-source … --cloudos-source … --expect <id>` (with `--replace-stale` when replacing an outdated template), and clones the machine from the result.

The setup boot fails when an app it should remove stays, and the adopt fails when the build's key differs from the one `find` computed, so a build is never saved under an id later creations would not find. Each is a step of its own with its duration, and a failed one shows the reason `vphone-cli` gave.

Per-patch overrides from New Machine's **Patch Settings** split the way the template key splits them:

- Boot-chain overrides, except those for iBSS, iBEC and LLB, are part of the key: the template is built with them, and `find` looks for one with them.
- Guest patch overrides are not: the template is built without them. After the clone, the creation records them on the new machine with `fw set-patches` and writes them with `cfw update-environment` through the helper (the **Apply guest patches** step) before its first boot. A template therefore never hands one creation's guest patch choice to another.

Once it has built a template, the creation offers to delete the two IPSWs it came from; nothing is deleted without confirmation.

### Managing templates in Launchpad

- **File > Templates…** lists every library's templates with their machines, slimming, size and state, upgrades upgradable templates offline (**Upgrade** / **Upgrade All**), and deletes them.
- **Guest System…** (in a machine's Actions menu and inspector) switches a running machine's service profile and restores system apps the template removed.
- The machine list shows each machine's exclusive disk use beside what its files allocate; in the inspector, point at **Allocated** to see it. These are the blocks no other machine or template holds, which deleting it frees. A local Time Machine snapshot taken before keeps them until it expires.

## See also

- [Templates](templates.md)
- [Create many machines](many-machines.md)
- [Firmware preparation](../firmware/firmware-preparation.md)
- [Launchpad CLI](../launchpad/launchpad-cli.md)
