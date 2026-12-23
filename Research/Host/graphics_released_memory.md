# Graphics Memory the Guest Took Back

On a Mac with macOS 26, guests crashed at random under load: signed code pages
with foreign content, kernel zones changed after free, compressed pages that no
longer decompressed. The damage was often an 8-bit image with 128-byte rows, or
zeros. The writer was the host's GPU, through mappings of guest pages that
outlived the guest's own use of them.

## Cause

ParavirtualizedGraphics runs the graphics of a guest process as a *task*, either
in our process (`PGLocalTask`) or in a service process of its own
(`PGRemoteTask`, `com.apple.gpusw.ParavirtualizedGraphicsGPUTask`). The two treat
returned memory differently. The guest returns it with a *discard* followed by an
*unmap*, and then reuses the pages.

In our process:

- On the discard, `PGSharedBufferResource` drops its `MTLBuffer`. The buffer
  wraps a `mach_vm_remap` of the guest pages.
- A linear texture made on that buffer (`newTextureWithDescriptor:offset:bytesPerRow:`)
  is a resource of its own and retains the buffer. The mapping stays, writable and
  wired for the GPU.
- When the guest uses the memory again, `ensurePhysical` makes a second buffer
  for the new pages. The texture still points at the old ones, so the next draw
  or clear lands in memory that now belongs to something else.

The service uses `PGDetachBufferResource` and `PGDetachHeapResource` instead. They
keep the buffer, call `detachBacking` on the discard and
`replaceBackingWithRanges:readOnly:` on the next use, so its textures follow.

Without the fix, two signed code pages were caught when they changed. Both lay in a
mapping that the guest had already unmapped. One then held an image mask, the other zeros.

## Which macOS uses which

| macOS | Tasks of guest processes |
| --- | --- |
| 26.7.2 | In our process, unless `enableProcessIsolation` is set on the `PGDeviceDescriptor`. It is off by default |
| 27.2, 27.3 | Always in the service. The property is gone |
| 15.2 to 26.6 | Not checked |

The task of the guest kernel runs in our process on all of them. In two rounds with the
service, no page of guest RAM was still mapped for the GPU in our process after the guest
had unmapped it. This check cannot see into the service.

The chip makes no difference to the choice. The crashes were seen on Apple M1, the only
chip tested with macOS 26.

## Fix

`vphone_pg_use_task_service` in `vphone_hv_gpu.m` sets the property if the service
is part of the framework. This needs no entitlement. The framework starts one
sandboxed service process for each guest process that draws, and ends it with that
process or with `vphone-hv`. The commands and shaders of guest apps are then
handled there and no longer inside `vphone-hv`.

Without the service, the guest's graphics stay in our process, as before, and the
log says once per start: `[PG] WARNING: macOS … has no graphics service`.

The service costs frames. While apps were started without a pause on an M1 with 8 GB, the
guest drew 48 frames per second with it and 63 without. On a second one it was 32 with the
service, 46 without and 45 with the detach patch below.

## Alternative: detach in our process

Commit dcc9aefa, in the history of #1212, keeps the graphics in our process and makes the
framework pick its detaching resources there. `vphone_hv_gpu_detach.m` adds the method that
`PGLocalTask` lacks for this, `addressRangesForVirtualPage:length:readOnly:`, and answers yes
to `supportsResourceDetachBacking`, `supportsBufferWithAddressRanges` and
`supportsHeapWithAddressRanges`. The method reads the host addresses from the page table of
the task. The note in that commit has the details.

In ten rounds of 4 minutes the guest did not panic. `atc` crashed in two of them, which also
happened once with the service. The patch was dropped because it depends on private classes,
signatures and variables of the framework, and because guest commands and shaders stay in
`vphone-hv`. To pick it up again:

- `detachBacking` fails while the GPU still uses the memory, and the framework ignores that.
  The commit repeats it on a discard. Deleting a resource needs the same.
- The visitor of `visitPagesInRange:length:visitor:` returns `BOOL` and stops on `NO`. The
  commit declares it as `void`.
- The patch is only needed once the framework makes a task for a guest process in our process.

## Limits

- If the service process of an app ends, the guest restarts its GPU and goes on. If the
  one of the screen compositor ends, the guest hangs in `Trying to restart GPU` and has to
  be stopped. A crash of the graphics code in our process would have ended
  the whole VM.
- A service that is there but may not start, which takes a sandbox around `vphone-hv`,
  hangs the guest too.
- Under heavy load on an 8 GB Mac, iOS can restart SpringBoard for exceeding its own memory
  limit (`JETSAM_REASON_MEMORY_HIGHWATER`), and its watchdog can stop apps that take over 10 s
  to appear. SpringBoard restarts and watchdog stops also happen without the service.

## Tests

`make -C VPhoneHypervisor test-gpu-tasks` creates a device as vphone does and checks
the class of the tasks that the framework makes, and the case without the service.
