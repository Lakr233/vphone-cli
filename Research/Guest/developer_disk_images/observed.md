[Developer disk images on virtual guests](../developer_disk_images.md)

# What was observed live

## Result

**Olive already passes host DDI selection and TSS personalization.** The host
chooses the public tvOS cryptex DDI, successfully personalizes it, transfers
the assets, and waits inside the remote install operation. The guest has all
the transferred files but stops staging after the first asset. It never
mounts or registers a DDI.

The strongest candidate is the known `cryptexd` protection-class failure
documented in [DeviceHub screen viewing](../devicehub_screen_viewing.md).
Olive lacks that workaround because the HomePod preset deliberately excludes
the broad iPhone environment package that carries it. The first experiment
should port the **cryptexd-only staging workaround**, then retry Apple's
ordinary install. There is no evidence that Olive currently needs a TSS
bypass or host identity spoof.

The actual `fcntl` errno has not been captured on Olive. Its staging layout
is strong circumstantial evidence, not proof that the iOS failure is identical.
Later grafting, executable admission and service startup are still untested.

## What was observed live

CoreDevice's device list reports:

| Field | Olive |
| --- | --- |
| Platform / device type | tvOS / homePod |
| Reality | virtual |
| Transport / tunnel | wired / connected, TCP |
| Pairing | paired, manualPairing |
| Developer Mode | enabled |
| Production fused | true |
| Internal OS build | false |
| DDI services | false |

The host already advertises the capability to enable DDI services. USB
enumeration, pairing and the trusted tunnel have therefore progressed far
enough to attempt preparation. `connected (no DDI)` describes a preparation
state; it does not identify which preparation step failed.

Relevant host log sequence, all 2026-10-23 local time (UTC−03:00):

```text
10:52:17.269 Planning to use local DDI from 27B48 at
             /Library/Developer/DeveloperDiskImages/tvOS_DDI
10:52:17.288 Device version 27.2 >= minimum 27.0 for Optional(tvOS).
             Cryptex DDI supported: true
10:52:17.301 Using Cryptex DDI path
10:52:17.307 Device identity: chipID=65025, boardID=144,
             securityDomain=1, productClass=tvOS,
             effectiveProductionStatus=prodFused
10:52:17.308 Resolved cryptex variant name
             'tvOS Customer Developer Disk Image Cryptex'
10:52:18.888 Successfully personalized Cryptex DDI
10:52:18.888 Installing Public Cryptex DDI with ephemeral=false
```

The UUID in these messages matches Olive's CoreDevice record. The TSS request
uses Cryptex1 chip `0xff10`, product class `0xf4`, type 3, subtype 2, nonce
domain 4, the virtual device's UDID and a nonce. There is an actual successful
response, not just a request or an inference from manifest contents.

A one-second `sample` of CoreDeviceService shows its install worker waiting in:

```text
Cryptex.install(onto:options:)
  Cryptex.installRemotely(onto:options:)
    cryptex_remote_service_install2
      -[CryptexRemoteService sendRequestSync:response:]
        xpc_remote_connection_send_message_with_reply_sync
          semaphore_wait_trap
```

Read-only vphoned RPC inspection finds:

```text
/System/Developer                                      empty
/usr/lib/libdevicehubfix.dylib                          absent
/var/mobile/Library/Caches/vphone-devicehubfix.log       absent

/private/var/run/com.apple.security.cryptexd/codex.system/
  remote/frMX0g/
    gdmg   15876608 bytes
    ginf        428 bytes
    gtcd       1763 bytes
    gtgv        229 bytes
    im4m       2977 bytes
  stage/protex.I7DKTq/
    im4m       2977 bytes
```

All six files have the install timestamp, 13:52:18 UTC. The cryptex mount
directory and persistent `codex.system/cryptex` store are empty. Two prior
boot directories retained by `dirs_cleaner` show the same first-asset-only
staging state. `cryptexd` is running without `DYLD_INSERT_LIBRARIES`.
The received `gdmg` size also exactly matches the host's selected cryptex
image, `022-22433-057.dmg`; this is a size comparison, not a content hash.

Later `devicectl device info ddiServices` requests time out while enabling
services. They do not prove a fresh install began: the original remote
install is still outstanding. Prospective guest log streams yielded no new
messages. The installed vphoned has no historical unified-log or stack RPC,
and this guest has no SSH environment; the original errno remains unknown.
As a final read-only recovery, guest Persist/Special trace files, timesync and
UUID text were assembled into a partial local log archive. This decoded 160
cryptexd entries, including the original request and transfer connections,
but no protection-class, copy-asset or staging error. The retained subset
does not establish the errno or rule out errors absent from that subset.
