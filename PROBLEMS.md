# Problems hit while building this, and how each was solved

Each entry: what was seen, the cause, the fix, and the test that keeps it fixed.
All were found by running the code, not by reading about them.

## Interrupts and timing

### 1. Lost wakeup: check the flag, then sleep
- **Seen:** the SoC simulation hangs after "chain poll"; the finisher is never written.
- **Cause:** the firmware checked "interrupt arrived?", then slept with `waitirq`. The
  interrupt came in between, the handler ran and cleared the cause, and `waitirq`
  waited for an interrupt that never came.
- **Fix:** keep the line masked while checking, sleep (PicoRV32's `waitirq` returns on
  a pending interrupt even when it is masked), then unmask so the handler runs.
- **Test:** `make irq-variants` builds the wait three ways from one source. The
  masked sleep (`-DSLEEP_WAIT`) must print the same log as the shared binary. The
  racy one (`-DRACY_WAIT`, window widened so it fails every run) must hang until
  the SoC bench's watchdog fires.

### 2. Renode's PicoRV32 never wakes from `waitirq`
- **Seen:** on Renode 1.17.1 the firmware hangs in `waitirq`. This happens whether
  the MVU interrupt is masked or not.
- **Cause:** Renode implements `waitirq` as a plain WFI (`TlibEnterWfi`). Even an
  unmasked timer interrupt does not wake it (20 s of virtual time). The same program
  with a spin loop instead of `waitirq` runs the handler at once. On the real core
  (the RTL here) `waitirq` returns.
- **Fix:** the shared binary waits by spinning on the flag with the line unmasked.
  This is race-free because nothing sleeps. The sleeping wait runs on the RTL only.
- **Test:** `make renode-waitirq-repro` (`renode/waitirq-repro/`, 30 lines of C). It is
  expected to fail on 1.17.1 and is not part of `make ci`.

### 3. A second, spurious interrupt entry
- **Seen:** Renode with the verilated MVU sometimes printed `2 irq` for one chain.
  Renode with the SystemC model and the RTL SoC always printed `1 irq`.
- **Cause:** Renode's PicoRV32 latches interrupts. At `retirq` it re-pends every
  line it still sees high. The handler's write-1-to-clear lowers the MVU line in the
  co-simulation, but the "line low" message can reach Renode after the `retirq`, so
  the handler runs again. A delayed deassertion (posted write, bridge, clock
  crossing) does the same on real hardware.
- **Fix:** the handler reads the cause first and ignores an entry with no cause
  (counted apart as spurious). It never counts a spurious entry as an event.
- **Test:** `chain irq: 12 done, 1 irq` must match on all three targets
  (`make logs-match`).

### 4. Loosely timed model never sees ABORT
- **Seen:** with the SystemC model, ABORT one bus cycle after START has no effect.
  The whole chain of 8 jobs finishes and STATUS reads DONE.
- **Cause:** the model added up the delay of every DMA transaction and waited once at
  the end of the chain. Without a `wait()` no other SystemC process runs, so the
  CPU's ABORT write is only seen when the work is already done. Polling firmware
  cannot notice this; a control write in the middle can.
- **Fix:** wait for the accumulated delay after every descriptor, the point where the
  RTL checks for ABORT.
- **Test:** `make systemc-negative` builds the model with `-DMVU_LAZY_SYNC` and
  expects its own test to fail with "ABORT taken at a descriptor boundary".

## Bus and memory map

### 5. Renode reads unmapped addresses as 0
- **Seen:** a DMA read past the end of SRAM returned zeros and a warning in the Renode
  log. The RTL SoC reported a bus error for the same read.
- **Cause:** Renode's system bus answers unmapped accesses with 0. It has no error
  response that reaches an AXI manager or a TLM initiator.
- **Fix:** the SoC's DMA window is part of the design. In RTL it is
  `rtl/axi_window.sv` (DECERR at and above 0x10000), used both in the SoC and in
  the co-simulation shell. In SystemC it is `DmaWindow` (`TLM_ADDRESS_ERROR_RESPONSE`)
  in front of the Renode bridge.
- **Test:** the firmware's `error bus-read` and `error bus-write` lines (ERR_ADDR
  0x00010000) on all three targets.

### 6. A burst must not cross a 4 KB boundary
- **Seen:** the mutant with the page split removed (`MUT_NO_4K_SPLIT`) fails at once.
- **Cause:** an AXI4 burst must not cross a 4 KB boundary. An 8-row matrix at 0xFFF8
  needs two bursts, and only the second leaves the DMA window. So ERR_ADDR is 0x10000,
  not 0xFFF8.
- **Fix:** the transfer engine limits every burst to min(left, 16, words to page end).
- **Test:** the assertion `a_ar_page` in `rtl/mvu.sv`. The golden model's burst list
  (`B` lines) is compared burst by burst in both unit benches.

### 7. Renode's integration library does not forward interrupts by itself
- **Seen:** the verilated MVU raised `irq`, but Renode's CPU never saw it.
- **Cause:** `RenodeAgent::registerInterrupt` only records the signal. The library never
  calls `handleInterrupts()`, the function that sends changes to Renode.
- **Fix:** call `agent->handleInterrupts()` after every `eval()` of the model
  (`cosim/sim_main.cpp`). In the platform, `cosimToRenodeSignalRange: <0, +1>`
  and `0 -> cpu@4`.
- **Test:** `chain irq` on Renode with the verilated MVU.

## Tools

### 8. Renode 1.17.1's integration library does not build in socket mode (renode#1044)
- **Seen:** a compile error in `renode_bus.cpp` when the verilated model is built as
  an executable.
- **Cause:** `SocketCommunicationChannel::connect` gained a new signature;
  `renode_bus.cpp` still calls the old one.
- **Fix:** `cosim/renode-1044-connect.patch` builds the new argument struct, with
  `handshakeTimeout = 0` (0 means no receive timeout, the old behaviour). It is
  applied to a private copy at build time. Reported upstream with the patch.
- **Test:** `make cosim`.

### 9. Shared library or socket: decided by one property
- **Seen:** Renode tried to `dlopen` the co-simulation executable.
- **Cause:** without `address:` in the platform, Renode loads the model as a shared
  library. With it, Renode starts the executable and talks over sockets.
- **Fix:** `address: "127.0.0.1"` in `renode/soc_rtl.repl`.

### 10. `randomize()` needs an SMT solver at run time
- **Seen:** the Verilator bench built fine and then failed at its first `randomize()`.
- **Cause:** Verilator 5 solves constraints with an external solver (`z3`) when the
  simulation runs.
- **Fix:** `z3` in the dependencies (`scripts/install-deps-ubuntu.sh`).

### 11. Two Yosys versions, two dialects
- **Seen:** CI on Ubuntu 24.04 (Yosys 0.33) failed on `int'(…)`, which Yosys 0.70
  accepts. Yosys rejects `return` in functions, `'{default: …}` and `string`
  parameters in both versions.
- **Fix:** the RTL uses plain Verilog style in these places. The synthesis summary
  parses both Yosys output layouts.
- **Test:** `make synth` in the Ubuntu CI container and locally.

### 12. SystemC 2.3 and 3.0 differ in one macro
- **Seen:** CI (SystemC 2.3.4) failed with `SC_CURRENT_USER_MODULE` not declared;
  local builds (3.0.3) passed.
- **Fix:** `typedef Mvu SC_CURRENT_USER_MODULE;` in every module that uses
  `SC_THREAD` outside `SC_CTOR`.

## Test bench

### 13. A test that could not fail
- **Seen:** the mutant that ignores ABORT (`MUT_ABORT_IGNORED`) first passed the bench.
- **Cause:** the abort test accepted "chain finished before ABORT" as a valid outcome
  for every abort delay. So a unit that never aborts also passed.
- **Fix:** for delays shorter than a single job, ABORT must be taken. The bench
  reports how many abort runs really aborted.
- **Test:** `make mvu-negative` (all six mutants must fail).

## Found by a second review (v0.3)

A fresh review of v0.2 found no bug on any path the SoC runs. It found the problems
below, which no test of v0.2 could see.

### 14. The AXI window reordered responses with more than one burst outstanding
- **Seen:** in a new bench (`tb/tb_window.sv`), a good 4-beat read followed at once by
  a read above the limit: the DECERR beat came back first. The same for writes: the
  error B overtook the OKAY B of an earlier write. Three error writes in a row while
  BREADY was low gave only two B responses.
- **Cause:** the window answers errors itself and gets good responses from the SRAM,
  and it did not track what was still open. Without IDs, AXI requires responses in
  request order. A single `berr_pending` bit could not hold two error responses.
- **Why no test saw it:** the MVU keeps one transaction in flight, so the SoC never
  had a second burst outstanding.
- **Fix:** count the forwarded bursts still open per direction. An error burst is
  decoded only when that count is 0 and no error B is waiting.
- **Test:** `make window-test`: 2,000 reads and 2,000 writes, a quarter of them
  errors, up to three outstanding per direction, random stalls on both sides; it checks
  order, response codes, read data and final memory. The v0.2 window fails it.

### 15. Tests that were weaker than they looked
- The abort sweep only used delays at which ABORT is always taken, so "ABORT too late
  is ignored" never ran. It now goes past the end of the chain and needs both outcomes.
- The interrupt assertion restated the RTL assignment and could not fail. It is
  replaced by two that can: W1C of all end bits clears the line, and the line only
  rises at the end of a run or on an IRQ_EN write. "One transaction in flight" now
  checks open responses, not just AR and AW at the same time.
- The bench silently wrapped scenario addresses at or above 64 KiB onto low memory.
  It now fails on them.
- No scenario split a descriptor fetch or a DST write at 4 KB with an error in the
  second half. Four new scenarios cover descriptor, DST and vector splits.
- The random layout could step back over the previous object when it forced a 4 KB
  crossing (no seed in use did this).

### 16. Small mismatches between RTL and model
- START latches DESC_ADDR in the RTL. The model read it one delta cycle later. It now
  latches too.
- The RTL took any store with a byte lane set as a full write, so a byte store to CTRL
  could start the unit; the model rejected it. Both now ignore partial writes, and the
  spec says so.
- A failed CTL write-back (unreachable in this SoC) ended differently in RTL and model.
  Both now stop with BUS_ERROR at D.

### 17. `make` passed a failing bench
- **Seen:** while fixing #16, the unit bench printed `TB_MVU: FAIL (5 errors)` and
  `make ci` still ended with exit code 0.
- **Cause:** the recipe was `tb_mvu ... | grep TB_MVU`. The bench exits with an error
  code, but a pipeline returns the exit code of its last command, `grep`.
- **Fix:** `SHELL := /bin/bash` and `set -o pipefail` on each bench line (not globally:
  the lint recipe relies on Verilator's own non-zero exit being ignored). The window
  bench now also ends with `$fatal` on failure.
- **Test:** `make mvu-test` built with a mutant now fails (checked once by hand).

### 18. Yosys 0.72 aborts on PicoRV32
- **Seen:** after a Yosys update from 0.70 to 0.72, `make synth` stopped with
  `Assert 'cell->hasPort(ID::Y)' failed in kernel/consteval.h:136`, also on the
  unchanged v0.2 sources.
- **Cause:** the FSM extraction of PicoRV32's `mem_wordsize` register.
- **Fix:** `setattr -set fsm_encoding "none"` on that register before `synth_xilinx`,
  which keeps it a plain register. Function unchanged; resource counts moved slightly
  (3,216 LUTs in v0.3 against 3,318 in v0.2 with Yosys 0.70; the share of each cause
  was not measured).
