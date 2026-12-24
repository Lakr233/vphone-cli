[Machine templates](../machine_templates.md)

# Lifecycle, staleness and secrets

## Lifecycle

- **vm create** (default): key from the options and switches → lock →
  restore and `cfw install` into the staging folder → restore tree removed →
  offline trim (records `Steps.TrimTier`) → setup boot (step 0 deletes the
  snapshot; records `SnapshotDeleted`, `SetupDone`, the profile, groups and
  apps) → recorded key must equal the requested one → `freeze` → clone.
  A failure leaves the build; `vm template setup .building-…` runs the trim
  if the build stopped before it recorded one, retries the setup boot under
  the lock and freezes the build on success.
- **Launchpad** (2.9, `VPhoneLaunchpadCreationPipeline`, steps in
  `VPhoneLaunchpadCreationPlan`) first runs `vm template find --json` with
  the request (IPSW sources, device, preset and boot-chain overrides, disk
  size, slimming switches). A usable template is cloned at once. Otherwise it
  builds one in a temporary library machine `template-<8 hex>`: `vm new`,
  `fw prepare`, `fw set-patches` with the boot-chain overrides only,
  `fw patch`, the DFU restore and `cfw install` through the helper, without
  its own first boot; then `vm template trim <name> --tier …` (left out for
  trim none), `vm template setup <name> --strict [switches]` (headless; fails
  when an app it should remove stays), `vm template adopt <name> --json
  --iphone-source … --cloudos-source … --expect <id>` (the id `find`
  computed, or a second `find` once the restore downloaded the IPSWs; a
  build whose key differs fails the step with the differing fields), then
  `vm create <name> --template <id> --skip-first-boot --cpu … --memory …
  --network …`. When the request has guest patch overrides (the bundle's
  `fw patches` catalog places the patch outside the boot chain), the clone
  then gets `fw set-patches <name>` with every override and `cfw
  update-environment <name>` through the helper's existing verb, before its
  own first boot. An adopt refused because another
  create saved the same key meanwhile falls back to that template and deletes
  the build. The helper's root surface is unchanged: `cfw install` runs on
  the temporary machine, a visible library machine, before it is adopted,
  and the guest overrides go through its existing `cfw update-environment`
  on the clone; trim, setup and adopt run as the user. The setup boot's `vphone-vm` is
  spawned by `vphone-cli`, itself a pipe child of Launchpad like the
  pipeline's DFU boot, not through `vphone-launchpad-launcher`, so Launchpad
  is its responsible process while it runs: a privacy prompt would be
  Launchpad's own (it carries the microphone and location entitlements), and
  quitting Launchpad interrupts the build, which the quit confirmation for a
  running creation already covers. `vm template trim` and
  `vm template setup` on a library machine write an unfrozen `Template.plist`
  (key from its records) when it has none, and record their steps there.
  The setup boot trims nothing: it keeps the tier `vm template trim`
  recorded, and refuses a `--trim` that names another one.
- `freeze` and `adopt` refuse a record whose steps did not produce the key's
  slimming, and a trim whose snapshot was not deleted.
- `vm template adopt <vm> --expect <id>` refuses, before anything moves,
  unless the key the machine's records give hashes to `<id>`, the identifier
  `vm template find` gave the request
  (`VPhoneMachineTemplateKey.mismatch(expecting:known:)`). A hash cannot be
  undone, so the expected key is looked for among the library's templates and
  builds, then among the keys that differ from the machine's only in slimming
  (trim tier, setup boot, profile, groups, any subset of the default apps:
  some tens of thousands of hashes); when found, the refusal names each field
  (`removed apps: expected com.apple.findmy removed too, the machine still
  has it`), otherwise it spells out the machine's canonical description to
  compare with `find --json`'s key. With `--json` the refusal is also printed
  to stdout: `adopted: false`, `error: unexpected_template`, `message`, `id`
  (computed), `expected`, `key`, `expectedKey` (or null), `differences`,
  `canonicalDescription`, `steps`; the exit status is 1.

## Staleness

`VPhoneMachineTemplateKeys.evaluate` decides what `vm template list` prints:

| State | Holds when |
| --- | --- |
| nothing | the key resolves to itself, and no patch differs from what the plan wants |
| `UPGRADE AVAILABLE` (`needsUpgrade`) | format 3, and built with an older bundle, or a guest or Preboot patch drifted |
| `UPGRADABLE` (`stale` and `canUpgrade`) | format 2, and nothing below holds |
| `STALE` | format 1 or no setup boot; the preset is gone or does not resolve for these versions; the format-3 key resolves to another one; a patch that only a restore applies drifted; `FirmwareOriginals/` lacks a component the upgrade needs; built with a newer bundle; unreadable |

The series alone no longer makes a template stale. `vm create` rebuilds a
`STALE` template, but stops at one that is unreadable or from a newer bundle.
A template named with `--template` is used although it is stale, with a warning.

## Shared secrets

Every clone of a template shares its SEP root secret, gigalocker, Data/User
volume keys, `mobileactivationd.uuid`, the Data contents the restore wrote and
what the setup boot wrote: Setup done, the keychain items and caches of one
first boot, the removed-app backups and the service record. The setup boot
never pairs a host, signs in or unlocks with a passcode, so no trusted host or
account is shared. `vm create --no-template` builds a machine with secrets of
its own.
