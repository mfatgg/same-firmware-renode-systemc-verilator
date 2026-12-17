# One firmware binary, three simulation targets

[![ci](https://github.com/mfatgg/same-firmware-renode-systemc-verilator/actions/workflows/ci.yml/badge.svg)](https://github.com/mfatgg/same-firmware-renode-systemc-verilator/actions/workflows/ci.yml)

One bare-metal RISC-V firmware image runs **unchanged** (same SHA-256) on

1. a **Renode** virtual platform, with a custom accelerator modelled in **SystemC TLM-2.0** and co-simulated in a separate process;
2. the same Renode platform, with the accelerator as **SystemVerilog RTL** compiled by **Verilator** and co-simulated through Renode's integration library;
3. a full **RTL simulation** of the SoC (PicoRV32 CPU, SRAM, UART, accelerator) in **Verilator**, with a SystemVerilog testbench that decodes the UART line.

All three print the **same 453-byte console log, byte for byte**. `make ci` builds the firmware once, loads that one `fw.bin` into all three targets and compares the logs. (A different compiler gives a different binary: Ubuntu's `riscv64-unknown-elf-gcc` in CI produces another SHA-256 than the local Homebrew GCC, and the log is still identical.)

The device under test is a small int8 **matrix-vector unit (MVU)** with a DMA-style register interface, a digital stand-in for an in-memory-compute style accelerator. One spec ([spec/mvu.md](spec/mvu.md)), three implementations: a Python golden model, a SystemC TLM-2.0 model and SystemVerilog RTL. All three are checked against the same vectors.

## What `make ci` checks (measured 2026-12-17, local run from a clean tree, 2 min 41 s)

| Step | Result |
|---|---|
| Golden model unit tests (Python) | 7 tests pass |
| Firmware build (rv32im, 3.1 KB) | SHA-256 `dc5d58f59cf85ac8…` |
| Lint of own RTL (`verilator --lint-only -Wall`) | clean |
| SystemC model, standalone TLM test (312 vector jobs, 7 error jobs, ID) | 320 checks, 0 failures |
| SystemC negative control (planted sign bug) | 269 failing cases: the test catches it |
| Renode + SystemC MVU, unchanged firmware (Robot Framework) | `RESULT: PASS 20/20` |
| Renode + verilated MVU RTL, unchanged firmware (Robot Framework) | `RESULT: PASS 20/20` |
| MVU RTL unit bench: 312 golden + 2,000 constrained-random jobs, 8 error jobs, random bus latency | 0 errors, 64/64 ROWS×COLS pairs covered, 35,338 bus beats |
| RTL negative control (same planted bug) | 1,982 mismatches: the bench catches it |
| Full SoC in Verilator, same firmware | `RESULT: PASS 20/20` in 99,952 cycles |
| Console logs of the three runs | byte-identical |
| Yosys synthesis for Xilinx 7-series (`synth_xilinx`, 16 KiB SRAM) | 2,394 LUTs, 1,394 FFs, 8 DSP48E1, 4 RAMB36E1, 223 CARRY4 |
| Synthesized MVU netlist against the same unit bench | 0 errors |
| Same `make ci` in a clean Ubuntu 24.04 container (Ubuntu's GCC, SystemC 2.3.4, Yosys 0.33; Verilator 5.054 from source) | green; logs identical; Yosys 0.33 maps to 2,372 LUTs (counts depend on the Yosys version) |

The firmware prints results and checksums only, never cycle counts, so the logs can be compared byte for byte. The `CYCLES` register differs between the model (an annotated estimate) and the RTL (measured), by design.

## What it does **not** show

- **Synopsys VCS** is not used. Verilator is the open stand-in. Renode's DPI-based co-simulation layer also targets VCS and Questa, but that path was not run here.
- **No UVM.** The unit bench is a plain class-and-task SystemVerilog bench (constrained random with `dist`, assertions, scoreboard, hand-counted coverage bins). No agents, sequences, RAL or factory.
- **No FPGA board run.** The synthesis numbers are from Yosys without place and route or timing. No bitstream was built or loaded.
- **Not cycle-accurate between targets.** Renode is instruction-accurate; the SystemC model is loosely timed (LT) with an annotated delay.
- **No interrupts.** The firmware polls `STATUS` (PicoRV32's IRQ scheme is non-standard).
- **A toy accelerator.** 8×8 int8, single beats, no bursts, no bus-error detection.
- No commercial virtual-platform or emulation tooling of any kind.

## Run it

Needs: a RISC-V GCC (`riscv64-elf-` or `riscv64-unknown-elf-`), Verilator 5.054+ with `z3` (for `randomize()` with constraints), SystemC 2.3.4+ (C++17), Renode 1.17.1 (portable package) with its test requirements, Yosys, CMake, Python 3.

```bash
make ci                       # everything, compares the three logs at the end
make renode-test              # only the two Renode runs
make soc-test logs-match      # full RTL SoC, then compare
```

On Ubuntu 24.04, `scripts/install-deps-ubuntu.sh` installs the toolchain (Verilator built from source). The GitHub Actions workflow in `.github/workflows/ci.yml` does the same.

## Layout

| Path | What |
|---|---|
| `spec/` | MVU register spec, Python golden model and tests, vector generator |
| `fw/` | firmware: startup, linker script, memory map, test program |
| `systemc/` | MVU as a SystemC TLM-2.0 LT model; standalone test; Renode bridge executable |
| `renode/` | platform descriptions (SystemC and RTL variants), script, Robot test |
| `rtl/` | `mvu.sv`, `soc.sv`; vendored PicoRV32 and simpleuart (ISC) in `third_party/` |
| `tb/` | `tb_mvu.sv` (class-based unit bench), `tb_soc.sv` (SoC bench with UART receiver) |
| `cosim/` | AXI shell around the MVU and the Verilator harness for Renode co-simulation |
| `synth/` | Yosys scripts: 7-series resource counts, gate-level netlist for simulation |

## Things learned on the way

- **Renode 1.17.1's integration library does not build in Verilator socket mode.** A 2026-08 change gave `SocketCommunicationChannel::connect` a new signature, and `renode_bus.cpp` still calls the old one (reported upstream as renode/renode#1044). `cosim/renode-1044-connect.patch` fixes it in a private copy at build time.
- Renode loads a co-simulation binary as a shared library unless the peripheral has an `address`; with it, Renode starts the executable and talks over sockets.
- Verilator 5 solves `randomize()` constraints with an external SMT solver (`z3`) at run time. Without it, randomization fails at run time, not at build time.
- Yosys' built-in SystemVerilog frontend rejects `return` in functions, `'{default: …}` patterns and `string` parameters; Yosys 0.33 (Ubuntu 24.04) also rejects `int'(…)` casts that Yosys 0.70 accepts. The RTL avoids them, so one source serves Verilator and both Yosys versions.
- SystemC 2.3.x needs `SC_CURRENT_USER_MODULE` (or `SC_HAS_PROCESS`) for `SC_THREAD` in a hand-written constructor; 3.0 does not. Only a CI run on another distribution showed it.
- In a loosely timed model, the DMA delay is accumulated and waited once. The firmware stays correct because it polls a status bit instead of counting time.

## Licences

Own code: MIT (`LICENSE`). Third-party parts, and the tools that are used but not shipped: see [LICENSES.md](LICENSES.md).

Developed with an AI coding assistant. Every claim above is reproducible with `make ci`.
