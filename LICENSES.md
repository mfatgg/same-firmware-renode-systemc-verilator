# Licences of everything this repository contains or uses

Checked 2026-12-17 against the upstream files named here.

## Shipped in this repository

| Path | Origin | Licence | Note |
|---|---|---|---|
| everything not listed below | own work | MIT (`LICENSE`) | |
| `rtl/third_party/picorv32.v` | github.com/YosysHQ/picorv32 @ `ef203c2b0a3fb793280f5114941416c425c5b461` | ISC | unmodified; licence in `rtl/third_party/COPYING-picorv32` and in the file header |
| `rtl/third_party/simpleuart.v` | same repository, `picosoc/simpleuart.v`, same commit | ISC | unmodified; licence in the file header |
| `cosim/renode-1044-connect.patch` | patch against `renode_bus.cpp` of Renode 1.17.1 (github.com/renode/renode) | MIT (Renode) | contains three context lines of Renode code; MIT allows this with notice: Copyright (c) 2010-2025 Antmicro |
| `cosim/sim_main.cpp` | own code; structure follows `samples/fastvdma/sim_main.cpp` of github.com/antmicro/renode-verilator-integration @ `c9692ca32c8c160e0c268bd0f5207359cee1626d` | MIT (own); pattern from MIT code | no code copied verbatim beyond the library's API names |

## Used at build or test time, not shipped

| Tool or library | Version used | Licence | How it is used |
|---|---|---|---|
| Renode | 1.17.1 portable | MIT (`licenses/renode-license` in the package) | simulator; its `plugins/SystemCModule` (renode_bridge) and `plugins/IntegrationLibrary` are compiled into the build outputs |
| SystemC (Accellera) | 3.0.3 locally, 2.3.4 on Ubuntu 24.04 | Apache-2.0 | linked library |
| Verilator | 5.054 | LGPL-3.0-only OR Artistic-2.0 | tool; generated C++ is build output only |
| Z3 | 5.5.0 locally | MIT | solver called by Verilator at run time |
| Yosys | 0.70 locally | ISC | synthesis tool |
| RISC-V GCC | 16.2.0 (Homebrew `riscv64-elf-gcc`) | GPL-3.0 with GCC runtime exception | compiler; firmware links no libraries (`-nostdlib`) |
| Robot Framework and Renode test requirements | from `tests/requirements.txt` of Renode 1.17.1 | Apache-2.0 and others | test runner |

Build outputs (`build/`, CI artifacts) are not committed.
