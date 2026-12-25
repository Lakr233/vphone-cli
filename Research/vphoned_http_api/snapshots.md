[vphoned HTTP/WebSocket API](../vphoned_http_api.md)

# Removable system apps and APFS snapshots

These methods trim a guest that will serve as a template; `/v1/health` lists
them as `system_app_removal` and `apfs_snapshots`.

**`apps.remove_system {bundle_ids: [...], backup?: true, respring?: true, force}`**
(`VPhoneDaemon/Daemon/GuestAPI+SystemApps.swift`) removes Apple's removable
apps durably. For each identifier it reads the app's current `bundle_path`
from the live app list (the container UUID changes with every install, so
nothing is cached) and requires a `com.apple.` app whose bundle is
`/private/var/containers/Bundle/Application/<UUID>/<Name>.app`. An app under
`/Applications` or `/System` (Phone, Settings) is refused, as is any other
path shape (`GuestSystemAppPolicy.swift`). Then, in this order:

1. the whole container is cloned to
   `/private/var/db/vphoned/removed-system-apps/<bundle_id>.container` (root
   only, mode 0700, on the Data volume with the bundle containers, so the clone
   shares every block), with `<bundle_id>.manifest.json` beside it
   (`bundle_id`, `container_uuid`, `app`, `container_path`, `removed_at`). If
   the clone fails, a copy that keeps owners, modes, extended attributes and
   flags is made instead; the result's `backup_method` says which. A backup of the same app in the legacy directory (below) is removed
   once the new removal is done. `backup: false` skips this;
2. the app is unregistered from LaunchServices (icli's `unregisterApp`, as
   `apps.unregister`). LaunchServices can list it for a moment longer, and
   icli checks at once, so vphoned looks at the record again every 0.1 s for
   up to 2.5 s before it believes "still lists the app", unregisters once
   more if it is still listed, waits as long again, and only then fails the
   app (`GuestAppUnregistration`);
3. the container is removed recursively, with `SerializedPlaceholder.ipa`,
   `BundleMetadata.plist` and the container metadata.

Unregistering first matters: a registered app whose bundle is missing is
repaired by installd from the placeholder on the next boot
(`Research/Guest/post_setup_signin_and_appstore.md`). SpringBoard restarts once
at the end when anything was removed and `respring` is not false. The result
is per app, under `results`. `status` is `removed`, `absent` (not installed: a no-op that succeeds; a
removal an earlier call left half done, with its backup in place, is finished
instead), `unregistered_stale` (LaunchServices listed a container that is
gone) or `failed`. One app's failure does not stop the others; if any failed,
the call returns error `command_failed` (`error: "remove_incomplete"`) whose
body carries the same fields.

```json
{"method":"apps.remove_system","params":{"bundle_ids":["com.apple.news","com.apple.mobilephone"],"force":true}}
→ error: {"code":"command_failed","message":"1 of 2 apps were not removed; see results","removed":1,"failed":1,
   "results":[{"bundle_id":"com.apple.news","status":"removed","removed":true,"unregistered":true,
               "container":"/private/var/containers/Bundle/Application/6EB8…55A1","app":"News.app",
               "backup":"/private/var/db/vphoned/removed-system-apps/com.apple.news.container","backup_method":"clone"},
              {"bundle_id":"com.apple.mobilephone","status":"failed","removed":false,
               "error":"/Applications/MobilePhone.app is not in a bundle container under /private/var/containers/Bundle/Application; …"}],
   "respring":{"method":"frontboard_relaunch",…}}
```

**`apps.restore_system {bundle_ids?, respring?: true, force}`** moves each
backup container back to the UUID path its manifest names (validated as a
removal is) and registers the app in it with LaunchServices as a deletable
system app (`VPhoneDaemon/Native/vphoned_apps.m`: `registerApplication:`, then
`registerApplicationDictionary:`, then the containerized interface, each read
back). icli's `registerApp`, behind `apps.register`, refuses Apple's apps since
0.7.17. Without `bundle_ids` every backup is restored. An app that is
installed is reported `present` and its backup left alone; a restore that
moved the container but could not register it keeps the manifest, so calling
it again retries the registration. A backup in the backup directory goes back
with `rename(2)` (`restore_method: "rename"`). The first version of this verb
kept backups in `/private/var/mobile/Library/removed-system-apps`, on the User
volume, where `rename(2)` answers EXDEV; a backup found there (`legacy: true`;
the new directory is searched first) is copied back with owners, modes,
extended attributes and flags to a staging name beside the destination, renamed
into place and then removed (`restore_method: "copy"`; `warning` if the legacy
copy could not be removed). Results mirror the removal (`status` `restored`,
`present` or `failed`; `error: "restore_incomplete"` when any
failed). **`apps.removed_system`** lists the backups in both directories;
`other` and `legacy_other` name entries without a bundle
identifier, such as `News.container` backups made by hand before this verb
existed.

**`apfs.snapshots {mount?: "/"}`** lists snapshots with
`fs_snapshot_list`, through IcliKit (`VPhoneDaemon/Daemon/GuestAPI+Storage.swift`).
**`apfs.snapshot.delete {mount?: "/", name? | prefix?, force}`** deletes with
`fs_snapshot_delete` only snapshots named `orig-fs.disabled.rn-*`, the sealed
update snapshot CFW install renamed (`GuestSnapshotPolicy.swift`). A `name` or
`prefix` that does not start with that is refused, `com.apple.os.update-*`
included; with neither, every `orig-fs.disabled.rn-*` snapshot is selected.
A selection that matches nothing succeeds with nothing deleted, and a snapshot
already gone (ENOENT) is listed under `already_deleted`. A refusal from the
kernel stops the call: EINVAL and ENOTSUP are invalid requests; EPERM or
EACCES (`reason: "not_permitted"`: vphoned is not root or lacks
`com.apple.private.vfs.snapshot`; `com.apple.developer.vfs.snapshot` alone is
refused), EBUSY (`reason: "busy"`, `retryable:
true`: mounted, or APFS is still merging an earlier deletion) and anything
else return `command_failed` with `reason`, `retryable`, `errno`, `snapshot`
and the `before`/`deleted`/`after` listings. Why and when to call it:
`Research/Guest/template_snapshot_deletion.md`.

```json
{"method":"apfs.snapshot.delete","params":{"force":true}}
→ {"mount":"/","before":["orig-fs.disabled.rn-4EC2…ECB9"],"deleted":["orig-fs.disabled.rn-4EC2…ECB9"],
   "already_deleted":[],"after":[],"remaining":[]}
```

The path, identifier, manifest, snapshot-name and errno rules, and the
`fs_snapshot_list` batch parser, are checked on the Mac without a guest:

```sh
VPhoneDaemon/Tests/run-system-maintenance-tests.sh
```
