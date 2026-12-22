# One firmware binary, three simulation targets

[![ci](https://github.com/mfatgg/same-firmware-renode-systemc-verilator/actions/workflows/ci.yml/badge.svg)](https://github.com/mfatgg/same-firmware-renode-systemc-verilator/actions/workflows/ci.yml)

One bare-metal RISC-V firmware image runs **unchanged** (same SHA-256) on

1. a **Renode** virtual platform, with a custom accelerator modelled in **SystemC TLM-2.0** and co-simulated in a separate process;
2. the same Renode platform, with the accelerator as **SystemVerilog RTL** compiled by **Verilator** and co-simulated through Renode's integration library;
3. a full **RTL simulation** of the SoC (PicoRV32 CPU, SRAM, UART, accelerator, AXI interconnect) in **Verilator**, with a SystemVerilog testbench that decodes the UART line.

All three print the **same 706-byte console log, byte for byte**. `make ci` builds the firmware once, loads that one `fw.bin` into all three targets and compares the logs. (A different compiler gives a different binary: Ubuntu's `riscv64-unknown-elf-gcc` in CI produces another SHA-256 than the local Homebrew GCC, and the log is still identical.)

![One fw.bin with the same SHA-256 runs on three simulation targets; each writes a UART log, and CI fails if the three logs differ by one byte](docs/one-binary-three-logs.svg)

Write-up with the bugs that showed up between the targets: [One firmware binary, three simulators](https://asknau.com/en/tech-blog/2026/12/20/same-firmware-three-simulators/).

The device under test is a small int8 **matrix-vector unit (MVU)**, a digital stand-in for an in-memory-compute style accelerator. One spec ([spec/mvu.md](spec/mvu.md)), three implementations: a Python golden model, a SystemC TLM-2.0 model and SystemVerilog RTL, all checked against the same scenarios. Version 2 adds the parts where real designs go wrong:

- a **descriptor chain** in memory with an OWN bit and write-back of a completion code;
- **AXI4 INCR bursts** of up to 16 beats, split at **4 KB boundaries**;
- **bus errors** (DECERR from the SoC's DMA window) with the failing burst's address in `ERR_ADDR`;
- an **interrupt** with enable bits and write-1-to-clear status, served by a PicoRV32 interrupt handler;
- **ABORT** of a running chain at the next descriptor boundary;
- **random back-pressure** on every AXI channel in the RTL benches.

[PROBLEMS.md](PROBLEMS.md) lists the 18 real problems hit on the way (a lost interrupt wakeup, a Renode CPU model that never wakes from `waitirq`, spurious interrupts from late deassertion, a loosely timed model that never sees ABORT, …), each with its cause, fix and the test that guards it.

## What `make ci` checks (measured 2026-12-20, local run from a clean tree, 2 min 41 s)

| Step | Result |
|---|---|
| Golden model unit tests (Python) | 11 tests pass; 231 scenarios generated (per-case, chained, 200 random chains, 18 error and 4 KB-split cases) with the exact burst list each must produce |
| Firmware build (rv32im, 7.5 KB, interrupt entry in `crt0.S`) | SHA-256 `197ee9dcc44b22e6…` |
| Lint of own RTL (`verilator --lint-only -Wall`: MVU, AXI window, AXI-to-SRAM, SoC) | clean |
| SystemC model, standalone TLM test: all 231 scenarios burst by burst, register semantics (incl. ignored partial writes), abort | 1,399 checks, 0 failures; ABORT taken after 1 of 8 descriptors |
| SystemC negative controls | planted sign bug: 20 failed checks; delay waited once per chain (`MVU_LAZY_SYNC`): "ABORT taken at a descriptor boundary" fails |
| Renode + SystemC MVU, unchanged firmware (Robot Framework) | `RESULT: PASS 24/24` |
| Renode + verilated MVU RTL, unchanged firmware (Robot Framework) | `RESULT: PASS 24/24` |
| MVU RTL unit bench: 231 golden scenarios, 300 abort timings (from right after START to after the end of the chain), 1,000 constrained-random chains near 4 KB boundaries, random AXI stalls and memory latency | 0 errors; 200 of 300 aborts taken, 100 too late and ignored; 123,986 bus beats, 721 page splits; covergroups: 64/64 ROWS×COLS, all end states and error codes |
| AXI window unit bench (`tb/tb_window.sv`): 2,000 reads and 2,000 writes, a quarter of them to addresses above the window, up to 3 outstanding per direction, random stalls | 0 errors: response order, DECERR, RLAST, read data, final memory |
| Mutation test: 6 planted RTL bugs (below) | 6 of 6 caught |
| Full SoC in Verilator, same firmware | `RESULT: PASS 24/24` in 140,224 cycles |
| Interrupt-wait variants on the SoC: sleeping wait / racy wait | same log / hangs, watchdog fires |
| Console logs of the three runs | byte-identical |
| Yosys synthesis for Xilinx 7-series (`synth_xilinx`, 16 KiB SRAM; Yosys 0.72) | 3,216 LUTs, 2,584 FFs, 8 DSP48E1, 4 RAMB36E1, 251 CARRY4 |
| Synthesized MVU netlist against the same unit bench (coverage from bus observation only) | 0 errors |

The firmware prints results and invariants only, never cycle counts or anything that depends on timing, so the logs can be compared byte for byte. Example: the abort test prints "abort of a running chain ok" if the unit stopped at a descriptor boundary with consistent descriptors; how many jobs finished before the abort differs between targets and is not printed.

### Mutation test (`make mvu-negative`)

Each line is a real bug planted with a `define` in `rtl/mvu.sv`; the bench must fail on each.

| Mutant | Bug | Caught by |
|---|---|---|
| `MVU_PLANTED_BUG` | vector bytes treated as unsigned | scoreboard: result mismatch |
| `MUT_NO_4K_SPLIT` | bursts not split at 4 KB | SVA `a_ar_page`; with assertions off, the burst-sequence check ("10 bursts, expected 13") |
| `MUT_W1C_CLEARS_ALL` | any STATUS write clears all bits | register test: "write 0 cleared DONE" |
| `MUT_ABORT_IGNORED` | ABORT ignored | abort test: "abort after 0 cycles not taken" |
| `MUT_ERRADDR_DESC` | ERR_ADDR shows the descriptor, not the failing burst | golden scenario `mat_bus_error` |
| `MUT_OWN_IGNORED` | OWN bit not checked | golden scenario `not_owned` |

The abort mutant first survived: the bench accepted "chain finished before ABORT" for every timing (PROBLEMS.md #13).

### v0.3: an independent review

A second review of v0.2 read the code without my test results. It found no bug on a path the SoC runs, and one real bug off it: the AXI window reordered responses, and could drop a write response, as soon as more than one burst was outstanding. The MVU never does that, so no test could see it. `tb/tb_window.sv` now drives the window with several bursts in flight and fails on v0.2's window. The review also found weak spots in the tests (an abort sweep that never reached "too late", an assertion that restated the RTL, silent address wrap in the bench) and three small RTL/model mismatches. While fixing them I found one more: `make` passed a failing bench, because its output went through `grep`. A Yosys update also needed a workaround. All are fixed; see [PROBLEMS.md](PROBLEMS.md) #14–18.

## What it does **not** show

- **Synopsys VCS** is not used. Verilator is the open stand-in. Renode's DPI-based co-simulation layer also targets VCS and Questa, but that path was not run here.
- **No UVM.** The unit bench is a plain class-and-task SystemVerilog bench (constrained random with `dist`, SVA, scoreboard, covergroups with a cross, mutation test). No agents, sequences, RAL or factory.
- **No FPGA board run.** The synthesis numbers are from Yosys without place and route or timing. No bitstream was built or loaded.
- **Not cycle-accurate between targets.** Renode is instruction-accurate; the SystemC model is loosely timed (LT) and synchronises once per descriptor.
- **The sleeping interrupt wait runs on the RTL only.** Renode 1.17.1's PicoRV32 never wakes from `waitirq` (PROBLEMS.md #2), so the shared binary spins on a flag set by the interrupt handler.
- **A small accelerator.** 8×8 int8, one outstanding burst, no caches, no MMU.
- No commercial virtual-platform or emulation tooling of any kind.

## Run it

Needs: a RISC-V GCC (`riscv64-elf-` or `riscv64-unknown-elf-`), Verilator 5.054+ with `z3` (for `randomize()` with constraints), SystemC 2.3.4+ (C++17), Renode 1.17.1 (portable package) with its test requirements, Yosys, CMake, Python 3.

```bash
make ci                       # everything, compares the three logs at the end
make renode-test              # only the two Renode runs
make soc-test logs-match      # full RTL SoC, then compare
make mvu-test mvu-negative    # RTL unit bench and mutation test
make renode-waitirq-repro     # minimal Renode waitirq repro (expected to fail on 1.17.1)
```

On Ubuntu 24.04, `scripts/install-deps-ubuntu.sh` installs the toolchain (Verilator built from source). The GitHub Actions workflow in `.github/workflows/ci.yml` does the same.

## Layout

| Path | What |
|---|---|
| `spec/` | MVU spec (registers, descriptors, bursts, errors, interrupt, abort), Python golden model and tests, scenario generator |
| `fw/` | firmware: startup with interrupt entry, linker script, memory map, test program |
| `systemc/` | MVU as a SystemC TLM-2.0 LT model, DMA window; standalone test; Renode bridge executable |
| `renode/` | platform descriptions (SystemC and RTL variants), script, Robot test, `waitirq` repro |
| `rtl/` | `mvu.sv`, `axi_window.sv` (DECERR, random stalls), `axi_sram.sv`, `soc.sv`; vendored PicoRV32 and simpleuart (ISC) in `third_party/` |
| `tb/` | `tb_mvu.sv` (class-based unit bench), `tb_soc.sv` (SoC bench with UART receiver and watchdog) |
| `cosim/` | AXI shell around the MVU and the Verilator harness for Renode co-simulation |
| `synth/` | Yosys scripts: 7-series resource counts, gate-level netlist for simulation |

## Licences

Own code: MIT (`LICENSE`). Third-party parts, and the tools that are used but not shipped: see [LICENSES.md](LICENSES.md).

Developed with an AI coding assistant. Every claim above is reproducible with `make ci`.
