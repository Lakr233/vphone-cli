# Lower X1 instructions a page at a time

Issue #1112: on iPhone19,4 iOS 27.2 (24B91020) under `vphone-hv` on an M4
host, `locationd` crash reports show `EXC_BAD_INSTRUCTION` on PAuth_LR words
(`AUTIBSPPCi`, `PACIBSPPC`) with termination `Killed: 9`.

## Failure

The host has neither FEAT_PAuth_LR nor FEAT_CPA, so every X1 site that static
lowering does not cover traps once per process into launchd's
`EXC_BAD_INSTRUCTION` server (`LaunchHook/VPhoneX1Exception.c`). The server
lowered one instruction per exception on one thread. Standalone executables
are not statically lowered, and each process gets its own private copy of a
page, so every process pays again for every site it runs.

An instrumented hook logged every exception of one boot of a jb guest
(3.1.0 bundle, M4 worker):

| | 3.1.0 |
| --- | --- |
| Exceptions in the first 200 s | 182,922 |
| Server busy time | 65.2 s |
| Server utilization, 5 s to 70 s of uptime | 90–94 % in every 5 s bucket |
| `vm_protect` / `vm_write` failures | 0 |
| Faults forwarded as SIGILL | 7, all from processes already gone |
| `locationd` faults per instance | 19,456 / 16,014 / 20,915 |

Nothing refused a patch and no process lacked the exception port. The server
was saturated: `locationd` needs 16–21 thousand exceptions to start, and
with the queue in front of it, it did not answer vphoned's
`GuestLocationdWatchdog` within 10 s. The watchdog sends SIGKILL, and a kill
that lands while a thread waits for its exception reply produces the report
in the issue: the pending `EXC_BAD_INSTRUCTION` on an X1 word, `Killed: 9`.
Each new instance starts again from unlowered pages, so the loop lasted until
boot load fell (two kills per boot here, seven in a row on another boot).
CommCenter (10,962 exceptions), bluetoothd (6,691) and every `xpcproxy`
waited in the same queue.

Of the patched exceptions, 47 % were `PAC*SPPC`, 36 % `RETA*SPPCi`, 11 %
`AUTI*SPPCi`, 6 % CPA and nearly none register forms. They touched 10,740
distinct (process, 16 KB page) pairs.

## Change

On each exception the server still lowers the faulting word, and now writes
the whole page in the same `VM_PROT_COPY` cycle with every PAuth_LR pair on it
lowered too (`vp_x1_lower_paired_page`, `LaunchHook/VPhoneX1Lowering.c`).

- A pair is an immediate-form epilogue (`RETAASPPCi`, `RETABSPPCi`,
  `AUTIASPPCi`, `AUTIBSPPCi`) whose label, `PC - imm16 * 4`, holds a prologue
  of the same key (`PACIASPPC`, `PACNBIASPPC`, `PACIBSPPC`, `PACNBIBSPPC`).
  Both words are lowered with the existing table. The pair is strong
  evidence that both are code; a word that only looks like one X1
  instruction is left to its own exception, as are register forms and CPA.
  It is not proof: in a 16 KB page that mixes `__text` with `__const`, a
  data word shaped like an immediate epilogue whose label lands on a real
  prologue of its key would be rewritten. For a random word that is about
  1e-7, but it is fixed per OS build rather than random per boot.
- The pages on either side are read too, so a pair that crosses a page
  boundary still lowers the half on the faulting page. An unreadable
  neighbour reads as zeros (UDF), which pair with nothing.
- The page is read after the target is stopped, so it cannot change between
  read and write. If it cannot be read, the server lowers the faulting word
  alone as before. If it reads but the faulting word has changed since the
  first read, nothing is written and the thread runs what is there now.
- Batching runs only when the launch probe found PAuth_LR missing. The
  probe tests PAuth_LR and CPA separately; on a host with native PAuth_LR
  but no CPA, CPA faults lower their own word alone, so no PAuth_LR pair is
  rewritten while its other half runs natively.
- The buffers are allocated once when the server starts, so nothing is
  allocated while launchd's own threads are suspended.

Lowering a pair early is safe for the same reason lowering on demand is: when
PAuth_LR traps, no PAuth_LR instruction runs natively, so a prologue and its
epilogue are never mixed between X1 and plain PAC. In the
3.1.0 trace, 84,446 of 84,447 immediate epilogues followed a fault on a
same-key prologue at their label (the last one's prologue ran before logging
started); none named a prologue of the other key.

## Validation

Same machine and boot procedure, instrumented build of this change:

| | 3.1.0 | page batch |
| --- | --- | --- |
| Exceptions | 182,922 | 18,310 |
| Server busy time | 65.2 s | 23.5 s |
| Saturated (≥ 75 %) | 5 s to 70 s | 5 s to 25 s |
| Mean time per exception | 356 µs | 1.3 ms |
| `locationd` exceptions | 19,456 per instance | 1,947 |
| Watchdog kills of `locationd` | 2 per boot | 0 |

`locationd` kept the PID it started with (66). `vm_protect` and `vm_write`
did not fail. The uninstrumented build then booted the same machine with no
watchdog kill and no new `locationd` report.

Host tests: `make test-x1-lowering` covers both keys, the non-branching
prologue, key mismatch, an epilogue that names a non-prologue, string data
shaped like `RETABSPPCi`, lone prologues, pairs across both page boundaries,
labels outside the window, words the caller already changed, and invalid
bounds.

## Remaining

Register-form epilogues and CPA still lower one per exception. They are 6 %
of the original exceptions and their prologue cannot be proven from the
instruction alone. Static lowering of standalone executables
([remaining standalone X1](standalone_x1_remaining_24A94425.md)) would remove
the exceptions entirely; this change only makes the runtime path cheaper.
