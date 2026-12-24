# TLB flushes for shadow tables

When `vphone-hv` flushes the guest's TLBs after an SPTM call, and which CPU does it.
The code is in `VPhoneHypervisor/vphone_hv_mmu.c` and `vphone_hv_trap.c`, the tests are
`Tests/ShadowTLBITests.c` (`make test-shadow-tlbi`), `Tests/TLBIStubTests.c`
(`make test-tlbi-stub`) and `Tests/OwedFlushModel.c` (`make test-owed-flush-model`).

The guest's user space runs on shadow tables that all vCPUs share. XNU changes a page
table only through SPTM calls, and when a call returns, XNU goes on as if every TLB had
dropped what the call took away. The return from the call (GEXIT) is therefore where
`vphone-hv` brings the shadow tables up to date and flushes.

## Debts

A CPU can find a changed guest entry before the call that changed it has returned, for
example when it enters another address space. It then carries the change into the
shadow. The CPU that made the call finds nothing left to change when it returns.

So each CPU has one word, `g_tlbi_owed`, that says what it has changed in the shadow
and not yet flushed on every CPU: nothing, one page, or everything. `shadow_on_change`
sets it under the shadow lock, before another CPU can see the new entry. A second page
makes it "everything", and so does a table or block entry that changed: all pages below it
left the shadow, and other CPUs may be in calls for any of them. `vphone_hv_tlbi_settle`
clears it after the CPU's own flush is done: after `hv_vcpu_invalidate_tlb` on macOS 27, and
when the guest stub that runs the `TLBI` comes back with `HVC #0x5057` on older hosts.

## Who flushes at the return from a call

Every return does two things:

1. It flushes what its own call has changed: one page by address, a range by ASID or
   completely, and a table, a whole root, nested tables or a shared region always, also if
   it finds nothing left to change. If a table on the way to a page has changed, it flushes
   completely, and so does the retype of a page that the shadow still knows as a table.
2. It takes over every debt of every other CPU, whatever pages the call was about, and
   flushes that on all CPUs too. Two pages together become "everything".

The debt itself stays until a broadcast flush covering its sequence has completed on all
CPUs: each CPU increments `g_tlbi_owed_seq[c]` under the shadow lock when it updates
`g_tlbi_owed[c]`, and `vphone_hv_tlbi_settle` advances `g_tlbi_flushed_seq[p]` only after
the broadcast flush taken over for peer `p` (and any `deferred_tlbi`) has actually
finished. A peer arriving while the first broadcast is still in flight still takes the
debt over; a peer arriving after it completed skips re-broadcasting the same generation.

A sequence number therefore stands only for the changes made before it was published, and
every change needs a new one after it. This matters where a CPU changes several L3 tables
while it holds the shadow lock for reading (`try_sync_existing_l3_range_rdlocked`: one page
in the tables of two permission variants, or a range over a 32 MiB border). A peer can take
the debt of the first table over, flush and settle it before the second table changes, so
the debt is recorded again after every table that changed, before the lock of that table is
released. All other writers of the shadow hold the lock exclusively. They record the debt
once, after their last change, and nobody can take it over with a change still to come.

A call could take over only the debts for its own pages. That was tried and dropped
(#1260): it saved three of four complete flushes on an M1, but launch times did not differ
clearly and the frame rate was the same, and it made the window below longer.

## What the rule relies on

1. A CPU that owes a flush does it before its guest code goes on. There are two exceptions.
   Inside an SPTM call it is deferred to the return from that call. And where the guest stub
   cannot run (MMU off, another kernel address space, the stub already running) it is kept
   for the next return, `HVC #0x5057` or trapped `ERET`. The debt stays until then, so the
   calls of other CPUs still take it over.
2. XNU drops its record of a mapping only after the call that removed it has returned. Until
   then the page is still named by any call that removes it for good.
3. A debt is visible before the shadow lock is released, so a CPU that finds an entry up
   to date also sees the debt for it, or the flush is already done. The debt covers all that
   the CPU took out of the shadow, and the CPU's own flush covers the whole debt before it is
   cleared. A flush that still waits in the guest stub counts as not done, also if the host
   has flushed something else in the meantime. Up to 3.3.2 neither held for tables: a CPU that carried a removed table owed, and
   in a call for one page also flushed, only the page it was looking for. A call for another
   page of the table then returned without its flush. The public sources of the iOS 18
   kernel do not rule that order out, those around the kernels of cloudOS 26.1 to 26.4 do. The
   kernels of cloudOS 26.5 and later are not public or not read.
4. The page of a debt has no ASID, and its flush covers all of them (`VAAE1IS`).
5. A flush by ASID covers what a call has changed, because it is used only when the range
   belongs to the address space that this CPU runs, and XNU uses one ASID at a time for it.
   If another CPU still owes a page of the range, the take-over makes the flush complete.
6. A call that `vphone-hv` does not follow page by page ends in a full resync, which
   always flushes completely.

## Which calls walk every table

A full resync walks every table of a process under the shadow lock, and raises the counters that
tell all other CPUs to walk theirs. Every other vCPU waits meanwhile, so it must stay rare. Up to
3.4.0 two frequent calls ended in one:

- `sptm_unnest_region` (11). XNU gives a process its own tables for part of the shared region, 32 MiB
  at a time, hundreds of times while apps launch. The arguments are the process's root, the
  region's root, the address and the number of pages. `vphone-hv` now syncs that range in both
  roots (`vphone_hv_sptm_publish_unnest`). If the arguments look different it still walks everything.
- An interrupted call that has run on. Its arguments are kept, and it is handled again as the call it
  was (`vphone_hv_sptm_take_replay`). `sptm_retype` (1) was missing from the list of calls for which
  that is done, and nearly all interrupted calls are retypes. A list of more than 64 pages, a nested
  interruption and more than 128 interrupted threads still end in a full resync. The number of pages
  of an unnest call is not in a snapshot, so after a restore that call walks everything once.

Measured with counters in test builds, on two M1 Macs (macOS 27) in the first 20 s of a start, one with an
iOS 26 and one with an iOS 27 guest. The last two rows are per second of real time, summed over the vCPUs:

| | 3.4.0 | now |
|---|---|---|
| Return from a page table call | 11.1 / 12.8 µs | 3.1 / 3.1 µs |
| Change of address space | 11.6 / 15.6 µs | 2.9 / 2.8 µs |
| Waiting for the shadow lock (readers) | 491 / 580 ms | 46 / 54 ms |
| All work of `vphone-hv` between exits | 1152 / 1302 ms | 470 / 471 ms |

The guest is quiet 28 to 35 s after a start instead of 34 to 40 s. Once it is quiet, there are few such
calls, and scrolling was equally fast before.

To check that the range is enough, a test build walked every table before and after 7000 of these calls
on iOS 27. Nothing was left to change inside the range. What it found outside belonged to calls that other
CPUs were making at the same time, each of which synced it at its own return.

## A window that stays

CPU X is removing a page and is still inside its SPTM call. CPU U write-protects the same
physical page, for copy on write, or clears its accessed and dirty state. The entry is empty
already, so XNU leaves it out and U's call returns. A thread on a third CPU can still write
through its old translation until X has flushed.

Hardware has this window too. In the public source of xnu-12377.121.6
(`osfmk/arm64/sptm/pmap/pmap.c`), `pmap_page_protect_options_with_flush_range` and the code
that clears the attributes skip an entry that is not valid, and neither looks at
`SPTM_PTE_IN_FLIGHT_MARKER`, which says that the flush for it is still running. On hardware
the window ends inside X's SPTM call. Here it ends with the flush at the return from the
call, so it lasts longer if the host pauses that vCPU. Once X has carried the change into the
shadow and owes the flush, a call of U takes the debt over. If the page has no other valid
mapping, XNU makes no SPTM call there, and the window lasts until X has flushed.

No page is freed through this window: a call that removes a page for good (`pmap_disconnect`)
does not leave the empty entry out.

In one case hardware is stricter. A new mapping at an address whose flush is still running gets
`SPTM_MAP_FLUSH_PENDING`, and `pmap_enter` tries again. Here the SPTM believes that its flush is
done while `vphone-hv` still owes it, so the guest gets no such answer. The call that maps finds
no old translation in the shadow, and only the debt that it takes over removes the old one from
the other CPUs. This is one more reason to take over every debt.

The SPTM is not public, and the kernels of cloudOS 26.5 and later were not read for this.

## The model test

`Tests/OwedFlushModel.c` runs SPTM calls on up to six modelled CPUs, each with a modelled TLB,
over the real shadow and debt code. It looks for a CPU that uses an old translation after the
call that removed it has returned: first in forced orders of events, then in random ones. Two
rules that are broken on purpose run as well and have to be caught: one takes over no debt, and
in the other a call for a table that finds nothing left to change does nothing at all. One forced order is the
window above, which has to show under every rule. Over the code before #1274 the real rule fails
in five of the forced orders. The model does not cover:

- a removed table of the shared region, which XNU does not do while the region is in use,
  judging by its public source; for that there is only a case in `Tests/ShadowTLBITests.c`
- how often an order comes up in a guest, or what it costs there
- whether the SPTM, which is not public, allows each order
- the order inside a return: sync, kicks and take-over are one step in the model. For a change of
  two tables `Tests/ShadowTLBITests.c` has the order inside it: a peer flushes and settles
  between the two tables, once forced and once with three threads for two seconds over a
  modelled TLB. With a debt for the first table only, both fail. That a debt is visible before
  the lock is released (point 3) is otherwise read in the code, not tested
- a change of the ASID, and a call that is interrupted and finished on another CPU
- a removed table whose page comes back as data or as the table of another process
- a guest that runs on while its flush waits because the stub cannot run
- a change of the shadow's bank in the random part; one forced order has it
