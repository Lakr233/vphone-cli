[Machine templates](../machine_templates.md)

# Setup boot

`VPhoneTemplateSetupBoot.run()` drives a `VPhoneTemplateSetupMachine`. The
real one (`VPhoneTemplateSetupVirtualMachine`) starts `vphone-vm` the way
`vm launch` does: `requireBootable` (a frozen template is refused),
`VPhoneBundleActivity.requireStopped`, this bundle's vphoned staged,
`VPhoneBootCommand.validate`; headless for `vm template setup` unless
`--window`, windowed in `vm create` like its first-boot check (the template's
setup boot is the guest's first boot). It talks to vphoned through
`vphone.sock`'s `rpc` verb and reads `guest_error`.

| Step | Calls | Deadline | Passes when |
| --- | --- | --- | --- |
| connect | `ping` every second | 300 s | vphoned answers |
| 0 snapshot | `apfs.snapshot.delete {force}` | 120 s | no `orig-fs.disabled.rn-*` in `remaining`/`after` (none to begin with is fine) |
| a skip | `setup.skip {force}`, any refusal retried | 600 s | `setup_done` |
| b settle | `setup.settle {timeout_ms ≤ 30000}` repeated, a progress line after each; after 180 s without progress, a capture and one reboot | 600 s overall, again from that reboot | `settled` (system apps expanded and data migration finished) |
| c apps | `apps.remove_system {bundle_ids, force}` | 300 s | every app `removed`, `absent` or `unregistered_stale` |
| d/e profile | `services.profile.apply {profile, groups, force}`, `services.profile` | 180 s | no `failed`; the record holds `signin_followup` and the extra groups; followupd and appleidsetupd disabled |
| f reboot | `processes.list` (launchd's `start_time`), `system.reboot {force}`, then `ping` and `processes.list` (10 s timeout) every 3 s | 300 s | vphoned answers with another launchd start time |
| f verify | `apfs.snapshots`, `setup.status`, `services.profile`, `apps.list`, `ping`, repeated | 120 s | no snapshot, Setup done, the profile recorded with `running` empty, no removed app listed |
| crash reports | `logs.crashes`, `files.remove {path}` for each report under `/Logs/CrashReporter/` | 60 s | (a warning on failure) |
| name | `device.name.set {}` | 30 s | (a warning on failure) |
| g stop | SIGINT to `vphone-vm` | 60 s | it exits without "turning it off" (the guest shut down within its 15 s) |

`setup.skip` is retried on any refusal: right after vphoned first answers on
a guest that just finished its first boot, it failed with "Cannot allocate
memory". The keys it writes are idempotent.

The setup boot is the guest's first boot, and the first boot's data migration
runs until 60–180 s after the VM starts (`Research/Guest/setup_assistant_skip.md`,
"The first boot after a restore"). Until it ends, SpringBoard has not decided
whether to run Setup, and FrontBoard ignores the request to restart it. Until
2026-10-09 `setup.skip` always restarted SpringBoard. FrontBoard ignored the
relaunch, the `launchctl stop` fallback failed with "144 Requestor lacks
required entitlement", and the step was retried until migration ended. That
took 45–98 s of every build (p4-src 87 s on 2026-10-08; 49, 56, 63, 79 and
98 s in later builds). vphoned now writes the keys and leaves SpringBoard alone
while migration has not finished (`respring: {restarted: false, reason:
"data_migration_pending"}`, logged as `SpringBoard left alone`). SpringBoard
reads the keys when migration ends. The settle step waits for the end of
migration (`data_migration_done`) as well as for the app expansion, so no
later step, and no template frozen from the boot, can come before it. Before
this change, that guarantee was only a side effect of the skip's retries:
`staged_system_apps` empties 26–67 s before migration ends.

This makes the steps report where the time goes, but it does not shorten the
boot. The wait is the migration (`SpringBoard.migrator`, which waits for
PosterBoard's poster migration), and every clone would otherwise repeat it.
Right after it ends, LaunchServices drops 7 records (265 → 258 apps) and
installd works for about 10 s, which the settle window covers before apps are
removed. Measured on `ss-raw` (27.0, never booted, reverted from a snapshot
between runs, 2026-10-09):

| Run | vphoned | setup-skip | settle | VM start → remove-apps | migration end → remove-apps |
| --- | --- | --- | --- | --- | --- |
| A | before | 98 s (11 refusals) | 11 s | 114 s | — |
| A2 | before | 56 s (6) | 10 s | 72 s | — |
| A3 | before | 54 s (6) | 10 s | 70 s | 14 s |
| N1 | after | 0 s | 64 s | 70 s | — |
| N2 | after | 0 s | 80 s | 86 s | 15 s |
| e2e (`vm create`, template 8e02beba26ce) | after | 0 s | 64 s | 69 s | — |

2.9.0 failed every creation on a slower Mac (a MacBook Air, 2026-10-09):
`setup.skip` was refused 14 times and its 120 s deadline ran out before data
migration ended. vphoned now passes the skip at once, and the settle step
waits for migration for up to 600 s, printing `waiting for the guest's
first-boot data migration (N s)` after each call of at most 30 s. The skip's
own deadline is 600 s too: a 2.9.0 vphoned (refused until migration ends)
gets through, and its refusals print `waiting for the guest's first-boot data
migration before SpringBoard can restart (N s)` at most every 30 s instead of
one error line each.

A first boot can also stall rather than run slowly. On a Launchpad template
build of iPhone17,3 27.0.1 (24A446) on 2026-10-15, the app expansion stopped
after four apps (216 → 220 registered). `staged_system_apps` then kept its 46
entries, installd used no CPU and DataMigrator kept running, all for the full
600 s. `vm template setup` run again on the same machine, which is a second
boot, settled in 45 s. The cause is not known. It looks like the iOS 27
userland on the 26.4 kernel losing a dispatch wake-up
(`Research/Guest/locationd_startup_deadlock.md`), but nothing from that boot
survived to show it. The settle step therefore watches the `signals` of each
`setup.settle` answer (`SettleStallWatch`). Progress is any change in the
staged count, the app count, installd's pid or the migration's state, or
installd using 0.2 s of CPU. When data migration has not finished and
nothing has progressed for `settleStall` (180 s; the quietest healthy
stretch, `SpringBoard.migrator`, took 26–67 s), the step does three things:

1. It captures the stall into the build log, best effort, within 120 s:
   installd's and DataMigrator's `processes.list` rows, installd's launchd
   record (`state`, `active count`, `runs`, `pid`, `immediate reason`,
   `last exit code`), and a 5 s whole-system spindump. vphoned cannot run a
   program, so the spindump runs as a launchd job
   (`com.vphone.settle-stall.spindump`, plist and report in
   `/private/var/tmp`). Its `installd` and `com.apple.datamigrator` sections
   are logged without their binary images, at most 250 lines each. The job
   and the report are removed afterwards, so a template frozen from the boot
   does not carry them.
2. It reboots the guest the way step f does.
3. It waits `settle` again, from the reboot.

A stall after that reboot is not rebooted again: the step fails at the new
deadline with "… within 600 s of the reboot that was to resume it". The
outcome records `settleReboots` and a warning, which `vm template setup`
prints in its summary.

The migration's length varies between runs, and so does the boot. Measured
from the end of migration, the old and the new flow both reach remove-apps
about 15 s later. The reboot step took either about 10 s or about 33 s (4 of 6
runs), with either vphoned. The guest's crash reports show why: a
`panic-full` "initproc failed to start … Library not loaded:
/usr/lib/libSystem.B.dylib … (no such file, no dyld cache)" right at a boot,
after which the VM boots again. It happened on the setup boot's first boot
(N3: a few seconds lost) and on the boot after its reboot (the e2e build: the
33 s reboot). The cause is not known yet. Every run also left `duetexpertd`
crash reports, every 10 s after the reboot ("Failed to initialize datavault
for DuetExpertCenterAsset"), and one `PridePosterExtension` crash during
migration.

Retries: a call that did not reach vphoned (no socket, guest not connected,
timeout) or that vphoned refused with `retryable: true` or `reason: busy`
(`apfs.snapshot.delete` on EBUSY) is repeated every 3 s until the step's
deadline. Other refusals fail the step, except `apps.remove_system`'s
`remove_incomplete`, whose `results` are read: a strict setup boot fails on
any app not removed; a lenient one reports it and leaves it out of the
recorded steps, so the adopted key says what was done. A template build (key
fixed) is always strict, and so is `vm template setup --strict` on a machine
(`VPhoneTemplateSetupPlan.requiresEveryApp`); a strict run also checks, once
the profile is applied, that nothing fell short of the plan
(`VPhoneTemplateSetupOutcome.deviations(from:)`) and fails before the reboot
if anything did.

After the reboot the verify step sometimes finds a removed app listed again
for a few seconds (`removed apps are installed again: com.apple.tv` three
times in one 27.0 build; News and TV for about 6 s on 26.6.2), and the next
poll finds it gone. The step's retries absorb it; a reappearance that lasted
past the 120 s deadline would fail the build.

An app left behind was seen once in two setup boots on 27.0 (2026-10-08,
Find My): "LaunchServices still lists the app after unregistration". icli's
`unregisterApp` looks at the record straight after `icli_unregister_app`, and
LaunchServices had not dropped it yet. The lenient setup boot then recorded
nine removed apps, `adopt` saved the template under a key `vm template find`
never computes for the default options, and every later create with them
missed it and built another 17.5 GB template (B1). vphoned now polls the
record every 0.1 s for up to 2.5 s, unregisters once more if it is still
listed, and only then fails the app (`GuestAppUnregistration`). It
reports `unregister_attempts` for an app that needed more than one call. The
setup boot keeps it (`VPhoneTemplateSetupAppResult.unregisterAttempts`),
prints `  <bundle id>: unregistered after N attempts` in its remove-apps step
and a summary line in its report, and records the counts in
`Steps.UnregisterAttempts`, so the race can be counted from build logs and
`vm template show`. Until 2026-10-09 the count never left vphoned (retest
G1). It does not tell a first check that still saw the app from one that did
not: an app that left LaunchServices while vphoned polled still counts 1. For Launchpad
the setup boot is meant to run with `--strict` and the adopt with
`--expect <id>` (below), so a template is never saved under a key the request
did not ask for.

On any failure the VM is killed, the failure names the step
(`VPhoneTemplateSetupFailure`), and nothing is recorded:
`recordSetupBoot` writes only a complete outcome (`SnapshotDeleted`,
`SetupDone`, `ServiceProfile`, `ServiceGroups`, `RemovedApps`; `TrimTier` is
left to the trim, and the snapshot is gone before the trim's record is ever
checked), so `freeze` keeps refusing the build.

The device name: `vphone-vm` pins the guest's name to the machine's name
(`device.name.set`) on every connect, and the pin lives in
`/var/db/vphone/devicename.plist` on the Data volume. Left in place, every
clone would show the template's name (its identifier, or the adopted
machine's name) until its own VM connects, and its first DHCP lease would
carry it (P1). The setup boot clears it last.

The crash reports: every build's first boot after `cfw install` (the setup
boot) writes a `panic-full-*.ips` of `initproc failed to start … Library not
loaded: /usr/lib/libSystem.B.dylib … (no such file, no dyld cache)`. That
panic is not the setup boot's. The restore reboots into the installed system
before `cfw install` has copied the OS cryptex onto the System volume (vphone
boots without the cryptex graft: every boot logs `cryptex1 sniff: ignition
failed: 8`, then `dyld[1]: ignition disabled`), so launchd finds no dyld
cache and the kernel panics; `vm create` and Launchpad wait for exactly that
panic as the sign that the restore's reboot happened. iOS writes the report
at the next boot, which is the setup boot, and the frozen template then gave
every clone a kernel panic it never had, plus a dozen `duetexpertd` crashes
(below). Matched by boot session UUID on 2026-10-09: `panic-full` reports in
setup-boot and clone crash lists all name the session of the restore's
post-restore boot in the `-dfu.log` (for example `A40A5DEA…` in
`template-0fa581ca-dfu.log`, `AF2B2981…` in `template-9530cc5e-dfu.log`,
written 2 s into that build's setup boot). A no-template machine gets the
same report at its first boot. Console logs of installed guests showed no
`panic(` in any boot: 0 in 35 boots of a trimmed, snapshot-deleted build, 19
of a clone of a fixed template and 24 of a `--no-template` machine, by
`system.reboot` and by `vm stop` + `vm start` (2026-10-09).

After the verify step the setup boot lists the reports (`logs.crashes`) and
deletes each one with `files.remove`; the report says `crash reports
cleared: 13 crash report(s): duetexpertd ×11, SiriSearchFeedback ×1,
panic-full ×1` (2026-10-09 build). A report it cannot delete is a warning, as
the device name is.

The report could be avoided at the source by stopping the DFU VM when iBoot
prints its banner after the restore, instead of waiting for the panic. That
would remove the panic and its report for every machine, `--no-template`
included, and save a few seconds. It is not done: it changes the stop
condition in both `vm create` and Launchpad (which must keep working with
older bundles of its series), and one full creation has to confirm that
nothing required happens in that boot; the logs show only Preboot mounted
before launchd.

The reboot step's 33 s: `system.reboot` is answered at once, and the first
`ping` a moment later can still reach the old vphoned; the `processes.list`
sent after it reaches vphoned as launchd stops it and is never answered, so
`vphone.sock`'s read timeout runs out. With the 30 s it had, the step took
33 s instead of 9–10 s in 4 of 6 builds (2026-10-09), and replaying the same
polling against a running guest hit it in 3 of 8 reboots (33.3–33.5 s). The
poll's `processes.list` now uses `VPhoneTemplateSetupTimeouts.rebootPoll`
(10 s): the same replay took at most 13.3 s, and a fresh boot answers within
a few seconds.

`duetexpertd` crashes about every 10 s from the first boot on every iOS 27.0
guest, template or not (13 reports on a `--no-template` machine with no trim,
no snapshot deletion and no service profile): `EXC_BREAKPOINT` in
`ATXEnableMobileAssetDataVault` (AppPredictionInternal, from
`_ATXInitializeInOwnerProcess`), "Failed to initialize datavault for
DuetExpertCenterAsset". Neither the trim nor the slimming causes it; the
trimmed profile turns `com.apple.duetexpertd` off, so it stops after the
setup boot's reboot. The reports clones used to show were the template's
first-boot ones; a clone of a template built with the cleanup had none after
12 reboots and 6 cold starts. A machine without the profile keeps crashing.

Measured on iPhone17,3 27.0 (24A435), 2026-10-08: Launchpad created
`p4-src` (first boot at Setup), `vm template setup p4-src` took 2 min 16 s
(Setup's restart refused for 87 s, settle 25 s, reboot 10 s, stop 4 s), the
image grew from 16.8 to 19.3 GB allocated. Two clones started through
Launchpad came up at the Lock Screen and unlocked to the Home Screen (with
"Trust This Computer?"), Setup done, 249 apps with the ten gone, 141 services
off and none running, no snapshot, device names `p4-a` and `p4-b`. Private
bytes (`ATTR_CMNEXT_PRIVATESIZE`) of each clone: 0.17 and 0.09 GB a minute in,
0.58 GB after seven minutes, against 3.2 GB for P2's never-booted template.
The template's own private bytes were 0.10 GB, the blocks both clones
rewrote. A Time Machine local snapshot counts as sharing, so measure a file
made after the latest one, as these clones were.
