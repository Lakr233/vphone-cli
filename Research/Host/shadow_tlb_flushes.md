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

| Call | It changed something itself | It found nothing left to change |
| --- | --- | --- |
| One page, or a range of pages | Flushes the page, or the whole range by ASID or completely | Takes over each debt that is one of its pages or "everything" |
| Scattered pages | Page by page as above | Page by page as above |
| One page or a range, but a table on the way has changed | Flushes completely | As for pages |
| A table, a whole root, nested tables, a shared region | Flushes completely, or by ASID | The same, always |
| Retype of a page | Flushes completely | Takes over every debt |

A debt that is taken over is flushed on every CPU by the CPU that returns. The debt
itself stays until the CPU that owes it has flushed too. All other debts are left alone.
From 3.3.0 until this rule, every return took over every debt, whatever pages its call was about.

## What the rule relies on

1. A CPU that owes a flush does it before its guest code goes on. There are two exceptions.
   Inside an SPTM call it is deferred to the return from that call. And where the guest stub
   cannot run (MMU off, another kernel address space, the stub already running) it is kept
   for the next return or `HVC #0x5057`. The debt stays until then, so the calls of other
   CPUs still take it over for their own pages.
2. A CPU relies on a removal only for the pages that its own call names. XNU drops its record
   of a mapping only after the call that removed it has returned. One case is not covered:
   write protection for copy on write, and clearing accessed and dirty state, skip a mapping
   that another CPU is removing at that moment, so their call does not name it. A thread on a
   third CPU can write through its old entry until the CPU that removes the mapping, or the
   one that carried the change, has flushed. Releases from 3.3.0 until this rule had the same window,
   except where a peer had already carried the change. A Mac without a hypervisor has it inside the SPTM
   call.
3. A debt is visible before the shadow lock is released, so a CPU that finds an entry up
   to date also sees the debt for it, or the flush is already done. The debt covers all that
   the CPU took out of the shadow, and the CPU's own flush covers the whole debt before it is
   cleared. Up to 3.3.2 neither held for tables: a CPU that carried a removed table owed, and
   in a call for one page also flushed, only the page it was looking for. A call for another
   page of the table then returned without its flush. The public sources of the iOS 18
   kernel do not rule that order out, those around the kernels of cloudOS 26.1 to 26.4 do. The
   kernels of cloudOS 26.5 and later are not public or not read.
4. The page of a debt has no ASID, and its flush covers all of them (`VAAE1IS`).
5. A flush of a range by ASID covers a page of that range that another CPU carried,
   because the call and the debt are about the same address space.
6. A call that `vphone-hv` does not follow page by page ends in a full resync, which
   always flushes completely.

## The model test

`Tests/OwedFlushModel.c` runs SPTM calls on up to six modelled CPUs, each with a modelled TLB,
over the real shadow and debt code. It looks for a CPU that uses an old translation after the
call that removed it has returned: first in forced orders of events, then in random ones. Three
rules that are broken on purpose run as well and have to be caught, so its output contains lines
about old translations; only the last line counts. It does not cover:

- a removed table of the shared region, which XNU does not do while the region is in use,
  judging by its public source; for that there is only a case in `Tests/ShadowTLBITests.c`
- how often an order comes up in a guest, or what it costs there
- whether the SPTM, which is not public, allows each order
