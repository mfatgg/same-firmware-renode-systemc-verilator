# vp-same-firmware: one firmware binary on Renode (+SystemC) and a Verilator RTL SoC.
# Tool paths can be overridden: make RISCV_PREFIX=riscv64-unknown-elf- RENODE_ROOT=...

RISCV_PREFIX ?= riscv64-elf-
CC      := $(RISCV_PREFIX)gcc
OBJCOPY := $(RISCV_PREFIX)objcopy
PYTHON  ?= python3
RENODE_ROOT ?= $(HOME)/tools/renode-1.17.1
RENODE_TEST ?= $(RENODE_ROOT)/renode-test
SYSTEMC_HOME ?= $(shell brew --prefix systemc 2>/dev/null || echo /usr)
VERILATOR ?= verilator
HOST_CXX ?= c++

# bash for `set -o pipefail`: a bench piped into grep must still fail the target.
SHELL := /bin/bash
B := build
CFLAGS := -march=rv32im -mabi=ilp32 -O2 -g -ffreestanding -nostdlib -nostartfiles \
          -Wall -Wextra -Werror -Ifw -I$(B) -T fw/link.ld

.PHONY: all fw golden lint systemc systemc-negative renode-test mvu-test window-test mvu-negative soc-test \
        logs-match synth mvu-gatelevel cosim irq-variants renode-waitirq-repro ci clean
all: ci

$(B):
	mkdir -p $(B)

$(B)/vectors.h $(B)/mvu_scenarios.txt: spec/golden.py spec/gen_vectors.py | $(B)
	$(PYTHON) spec/gen_vectors.py $(B)/vectors.h $(B)/mvu_scenarios.txt 200

golden:
	cd spec && $(PYTHON) -m unittest -q test_golden

$(B)/fw.elf: fw/crt0.S fw/main.c fw/platform.h fw/link.ld $(B)/vectors.h
	$(CC) $(CFLAGS) fw/crt0.S fw/main.c -o $@

$(B)/fw.bin: $(B)/fw.elf
	$(OBJCOPY) -O binary $< $@

$(B)/fw.hex: $(B)/fw.bin fw/bin2hex.py
	$(PYTHON) fw/bin2hex.py $< $@

fw: $(B)/fw.bin $(B)/fw.hex
	sha256sum $(B)/fw.bin | tee $(B)/fw.bin.sha256

# --- SystemC model: standalone test and the Renode bridge executable --------
systemc: $(B)/mvu_scenarios.txt
	cmake -S systemc -B $(B)/systemc -DUSER_RENODE_DIR=$(RENODE_ROOT) \
	      -DSYSTEMC_HOME=$(SYSTEMC_HOME) > $(B)/systemc-cmake.log
	cmake --build $(B)/systemc -j4 > $(B)/systemc-build.log
	$(B)/systemc/mvu_standalone $(B)/mvu_scenarios.txt

# Negative controls: the model with a planted sign bug, and the model that syncs only
# once per chain (MVU_LAZY_SYNC, never sees ABORT), must both fail their own test.
systemc-negative: $(B)/mvu_scenarios.txt
	@for v in MVU_PLANTED_BUG MVU_LAZY_SYNC; do \
	  $(HOST_CXX) -std=c++17 -O1 -D$$v -Isystemc -I$(SYSTEMC_HOME)/include systemc/mvu.cpp \
	      systemc/standalone_main.cpp -L$(SYSTEMC_HOME)/lib -lsystemc \
	      -Wl,-rpath,$(SYSTEMC_HOME)/lib -o $(B)/mvu_standalone_$$v || exit 1; \
	  if $(B)/mvu_standalone_$$v $(B)/mvu_scenarios.txt > $(B)/systemc-negative-$$v.log 2>&1; \
	  then echo "negative control $$v PASSED its test"; exit 1; fi; \
	  echo "negative control $$v caught: $$(grep -c '^FAIL:' $(B)/systemc-negative-$$v.log) failed checks," \
	       "first: $$(grep -m1 '^FAIL:' $(B)/systemc-negative-$$v.log | cut -c7-)"; \
	done

# --- Renode: unchanged firmware, MVU as SystemC model ------------------------
renode-test: fw systemc cosim
	mkdir -p $(B)/robot
	cd $(B)/robot && $(RENODE_TEST) $(CURDIR)/renode/fw.robot \
	      --variable FW_BIN:$(CURDIR)/$(B)/fw.bin \
	      --variable SC_BIN:$(CURDIR)/$(B)/systemc/mvu_renode \
	      --variable RTL_BIN:$(CURDIR)/$(B)/obj_cosim/Vmvu_axi \
	      --variable LOG_DIR:$(CURDIR)/$(B) -r $(CURDIR)/$(B)/robot

# --- Renode + Verilator: the MVU RTL as a co-simulated Renode peripheral ------
# Renode 1.17.1's IntegrationLibrary does not build in socket mode (renode#1044);
# cosim/renode-1044-connect.patch is applied to a private copy.
IL_SRC := $(RENODE_ROOT)/plugins/IntegrationLibrary
IL := $(CURDIR)/$(B)/il
cosim: $(B)/obj_cosim/Vmvu_axi

$(B)/obj_cosim/Vmvu_axi: cosim/mvu_axi.sv cosim/sim_main.cpp rtl/mvu.sv rtl/axi_window.sv cosim/renode-1044-connect.patch | $(B)
	mkdir -p $(IL)
	cp -r $(IL_SRC)/. $(IL)/
	patch -s -N -p1 -d $(IL) < cosim/renode-1044-connect.patch || true
	grep -q "SocketConnectionArgs args" $(IL)/src/renode_bus.cpp
	$(VERILATOR) --cc --exe --build -j 4 -O2 -Wno-fatal --top-module mvu_axi -Mdir $(B)/obj_cosim \
	      cosim/mvu_axi.sv $(MVU_RTL) cosim/sim_main.cpp \
	      $$(find $(IL) -name '*.cpp' | grep -v -E 'renode_dpi|cfu' | sort) \
	      -CFLAGS "-I$(IL) -I$(IL)/libs -DINVERT_RESET -std=c++17" -LDFLAGS -lpthread \
	      -o Vmvu_axi > $(B)/cosim-build.log 2>&1 || (tail -20 $(B)/cosim-build.log; false)

# --- Verilator: MVU unit test and full SoC -----------------------------------
VFLAGS := --binary --timing -Wall -Wno-fatal --assert -O2 -j 4
RTL3P := rtl/third_party/picorv32.v rtl/third_party/simpleuart.v
MVU_RTL := rtl/mvu.sv rtl/axi_window.sv rtl/axi_sram.sv
MUTANTS := MVU_PLANTED_BUG MUT_NO_4K_SPLIT MUT_W1C_CLEARS_ALL MUT_ABORT_IGNORED \
           MUT_ERRADDR_DESC MUT_OWN_IGNORED

mvu-test: $(B)/mvu_scenarios.txt
	$(VERILATOR) $(VFLAGS) --top-module tb_mvu -Mdir $(B)/obj_mvu $(MVU_RTL) tb/tb_mvu.sv \
	      -o tb_mvu > $(B)/verilate-mvu.log 2>&1 || (cat $(B)/verilate-mvu.log; false)
	set -o pipefail; $(B)/obj_mvu/tb_mvu +scenarios=$(B)/mvu_scenarios.txt +random=1000 | grep TB_MVU

# Mutation test: every planted bug (rtl/mvu.sv, MUT_*) must make the bench fail.
mvu-negative: $(B)/mvu_scenarios.txt
	@for m in $(MUTANTS); do \
	  $(VERILATOR) $(VFLAGS) -D$$m --top-module tb_mvu -Mdir $(B)/obj_mut_$$m $(MVU_RTL) \
	      tb/tb_mvu.sv -o tb_mvu > $(B)/verilate-mut-$$m.log 2>&1 || exit 1; \
	  if $(B)/obj_mut_$$m/tb_mvu +scenarios=$(B)/mvu_scenarios.txt +random=200 \
	      > $(B)/mut-$$m.log 2>&1; then echo "mutant $$m SURVIVED"; exit 1; fi; \
	  printf "mutant %-20s killed: %s\n" $$m \
	      "$$(grep -m1 -E '^ERROR|Assertion failed' $(B)/mut-$$m.log | sed 's/^.*Error: //' | cut -c1-70)"; \
	done

# Lint our own RTL strictly (PicoRV32's own style warnings are not ours to fix).
# AXI window alone: several bursts outstanding, errors mixed in, random stalls.
window-test:
	$(VERILATOR) $(VFLAGS) --top-module tb_window -Mdir $(B)/obj_window rtl/axi_window.sv rtl/axi_sram.sv \
	      tb/tb_window.sv -o tb_window > $(B)/verilate-window.log 2>&1 || (cat $(B)/verilate-window.log; false)
	set -o pipefail; $(B)/obj_window/tb_window | grep TB_WINDOW

lint:
	@if $(VERILATOR) --lint-only -Wall --timing --top-module soc $(RTL3P) $(MVU_RTL) rtl/soc.sv 2>&1 \
	      | grep -E '^%(Warning|Error).*rtl/(soc|mvu|axi_[a-z]+)\.sv'; then exit 1; fi
	@echo "lint: rtl/soc.sv, mvu.sv, axi_window.sv, axi_sram.sv clean under -Wall"

soc-test: fw
	$(VERILATOR) $(VFLAGS) -Wno-lint -Wno-style --top-module tb_soc -Mdir $(B)/obj_soc \
	      $(RTL3P) $(MVU_RTL) rtl/soc.sv tb/tb_soc.sv -o tb_soc > $(B)/verilate-soc.log 2>&1 \
	      || (cat $(B)/verilate-soc.log; false)
	$(B)/obj_soc/tb_soc +firmware=$(B)/fw.hex +uartlog=$(B)/rtl.log

# Interrupt-wait variants of the same source, RTL SoC only (Renode's PicoRV32 never
# wakes from waitirq): the sleeping wait must print the same log, the racy wait must
# lose the wakeup and hang until the bench's watchdog fires.
$(B)/fw_sleep.hex: fw/crt0.S fw/main.c fw/platform.h fw/link.ld $(B)/vectors.h
	$(CC) $(CFLAGS) -DSLEEP_WAIT fw/crt0.S fw/main.c -o $(B)/fw_sleep.elf
	$(OBJCOPY) -O binary $(B)/fw_sleep.elf $(B)/fw_sleep.bin
	$(PYTHON) fw/bin2hex.py $(B)/fw_sleep.bin $@

$(B)/fw_racy.hex: fw/crt0.S fw/main.c fw/platform.h fw/link.ld $(B)/vectors.h
	$(CC) $(CFLAGS) -DRACY_WAIT fw/crt0.S fw/main.c -o $(B)/fw_racy.elf
	$(OBJCOPY) -O binary $(B)/fw_racy.elf $(B)/fw_racy.bin
	$(PYTHON) fw/bin2hex.py $(B)/fw_racy.bin $@

irq-variants: soc-test $(B)/fw_sleep.hex $(B)/fw_racy.hex
	set -o pipefail; $(B)/obj_soc/tb_soc +firmware=$(B)/fw_sleep.hex +uartlog=$(B)/rtl-sleep.log | grep tb_soc
	cmp $(B)/rtl-sleep.log $(B)/rtl.log
	! $(B)/obj_soc/tb_soc +firmware=$(B)/fw_racy.hex +uartlog=$(B)/rtl-racy.log \
	      +watchdog=3000000 > $(B)/racy-negative.log 2>&1
	grep -q "watchdog" $(B)/racy-negative.log
	@echo "irq variants: sleeping wait prints the same log; racy wait hangs after" \
	      "'$$(tail -1 $(B)/rtl-racy.log)', watchdog fired"

# Minimal Renode repro: PicoRV32 timer IRQ, then waitirq. Expected to FAIL on Renode
# 1.17.1 (never wakes); a spin loop instead of waitirq passes. Not part of ci.
renode-waitirq-repro: | $(B)
	$(CC) $(CFLAGS) fw/crt0.S renode/waitirq-repro/wfi.c -o $(B)/wfi.elf
	$(OBJCOPY) -O binary $(B)/wfi.elf $(B)/wfi.bin
	mkdir -p $(B)/robot-wfi
	cd $(B)/robot-wfi && $(RENODE_TEST) $(CURDIR)/renode/waitirq-repro/wfi.robot \
	      --variable WFI_BIN:$(CURDIR)/$(B)/wfi.bin -r $(CURDIR)/$(B)/robot-wfi

# The core claim: same binary, byte-identical console output.
logs-match:
	cmp $(B)/renode.log $(B)/rtl.log
	cmp $(B)/renode-rtl.log $(B)/rtl.log
	@echo "3 console logs identical (Renode+SystemC, Renode+verilated MVU, full RTL SoC):" \
	      "sha256 $$(sha256sum < $(B)/rtl.log | cut -c1-16), firmware $$(cut -c1-16 $(B)/fw.bin.sha256)"

# --- FPGA leg without a board: synthesis for Xilinx 7-series, gate-level sim ---
synth: | $(B)
	yosys -q -l $(B)/synth-xc7.log -s synth/xc7.ys
	awk '/Printing statistics/{f=1} f' $(B)/synth-xc7.log \
	      | grep -E "(LUT[0-9]|FD[RS]E|DSP48E1|RAMB36E1|CARRY4)" | sort -u   # both Yosys 0.33 and 0.70 layouts

# The synthesized MVU netlist (Yosys generic cells) must pass the same unit bench.
mvu-gatelevel: $(B)/mvu_scenarios.txt
	yosys -q -s synth/mvu_netlist.ys > $(B)/mvu-netlist-synth.log 2>&1
	$(VERILATOR) --binary --timing -Wno-fatal -Wno-lint -Wno-style -O2 -j 4 --top-module tb_mvu \
	      -Mdir $(B)/obj_mvu_gl $(B)/mvu_netlist.v rtl/axi_window.sv rtl/axi_sram.sv tb/tb_mvu.sv \
	      -o tb_mvu > $(B)/verilate-mvu-gl.log 2>&1 || (tail -20 $(B)/verilate-mvu-gl.log; false)
	set -o pipefail; $(B)/obj_mvu_gl/tb_mvu +scenarios=$(B)/mvu_scenarios.txt +random=100 | grep TB_MVU

ci: golden fw lint systemc systemc-negative renode-test mvu-test window-test mvu-negative soc-test irq-variants logs-match \
    synth mvu-gatelevel

clean:
	rm -rf build
