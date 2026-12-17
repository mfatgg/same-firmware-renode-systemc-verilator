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

B := build
CFLAGS := -march=rv32im -mabi=ilp32 -O2 -g -ffreestanding -nostdlib -nostartfiles \
          -Wall -Wextra -Werror -Ifw -I$(B) -T fw/link.ld

.PHONY: all fw golden lint systemc systemc-negative renode-test mvu-test mvu-negative soc-test \
        logs-match synth mvu-gatelevel cosim ci clean
all: ci

$(B):
	mkdir -p $(B)

$(B)/vectors.h $(B)/mvu_vectors.txt: spec/golden.py spec/gen_vectors.py | $(B)
	$(PYTHON) spec/gen_vectors.py $(B)/vectors.h $(B)/mvu_vectors.txt 300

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
systemc: $(B)/mvu_vectors.txt
	cmake -S systemc -B $(B)/systemc -DUSER_RENODE_DIR=$(RENODE_ROOT) \
	      -DSYSTEMC_HOME=$(SYSTEMC_HOME) > $(B)/systemc-cmake.log
	cmake --build $(B)/systemc -j4 > $(B)/systemc-build.log
	$(B)/systemc/mvu_standalone $(B)/mvu_vectors.txt

# Negative control: the model with a planted sign bug must fail its own test.
systemc-negative: $(B)/mvu_vectors.txt
	$(HOST_CXX) -std=c++17 -O1 -DMVU_PLANTED_BUG -Isystemc -I$(SYSTEMC_HOME)/include systemc/mvu.cpp \
	      systemc/standalone_main.cpp -L$(SYSTEMC_HOME)/lib -lsystemc -Wl,-rpath,$(SYSTEMC_HOME)/lib \
	      -o $(B)/mvu_standalone_bug
	! $(B)/mvu_standalone_bug $(B)/mvu_vectors.txt > $(B)/systemc-negative.log 2>&1
	@echo "negative control: $$(grep -c 'FAIL: case' $(B)/systemc-negative.log) failing cases in the bugged model"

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

$(B)/obj_cosim/Vmvu_axi: cosim/mvu_axi.sv cosim/sim_main.cpp rtl/mvu.sv cosim/renode-1044-connect.patch | $(B)
	mkdir -p $(IL)
	cp -r $(IL_SRC)/. $(IL)/
	patch -s -N -p1 -d $(IL) < cosim/renode-1044-connect.patch || true
	grep -q "SocketConnectionArgs args" $(IL)/src/renode_bus.cpp
	$(VERILATOR) --cc --exe --build -j 4 -O2 -Wno-fatal --top-module mvu_axi -Mdir $(B)/obj_cosim \
	      cosim/mvu_axi.sv rtl/mvu.sv cosim/sim_main.cpp \
	      $$(find $(IL) -name '*.cpp' | grep -v -E 'renode_dpi|cfu' | sort) \
	      -CFLAGS "-I$(IL) -I$(IL)/libs -DINVERT_RESET -std=c++17" -LDFLAGS -lpthread \
	      -o Vmvu_axi > $(B)/cosim-build.log 2>&1 || (tail -20 $(B)/cosim-build.log; false)

# --- Verilator: MVU unit test and full SoC -----------------------------------
VFLAGS := --binary --timing -Wall -Wno-fatal --assert -O2 -j 4
RTL3P := rtl/third_party/picorv32.v rtl/third_party/simpleuart.v

mvu-test: $(B)/mvu_vectors.txt
	$(VERILATOR) $(VFLAGS) --top-module tb_mvu -Mdir $(B)/obj_mvu rtl/mvu.sv tb/tb_mvu.sv \
	      -o tb_mvu > $(B)/verilate-mvu.log 2>&1 || (cat $(B)/verilate-mvu.log; false)
	$(B)/obj_mvu/tb_mvu +vectors=$(B)/mvu_vectors.txt +random=2000

# Negative control: an RTL with a planted sign-extension bug must fail the bench.
mvu-negative: $(B)/mvu_vectors.txt
	$(VERILATOR) $(VFLAGS) -DMVU_PLANTED_BUG --top-module tb_mvu -Mdir $(B)/obj_mvu_bug \
	      rtl/mvu.sv tb/tb_mvu.sv -o tb_mvu > $(B)/verilate-mvu-bug.log 2>&1
	! $(B)/obj_mvu_bug/tb_mvu +vectors=$(B)/mvu_vectors.txt +random=200 > $(B)/mvu-negative.log 2>&1
	@echo "negative control: planted bug detected ($$(grep -c MISMATCH $(B)/mvu-negative.log) mismatches)"

# Lint our own RTL strictly (PicoRV32's own style warnings are not ours to fix).
lint:
	@if $(VERILATOR) --lint-only -Wall --timing --top-module soc $(RTL3P) rtl/mvu.sv rtl/soc.sv 2>&1 \
	      | grep -E '^%(Warning|Error).*rtl/(soc|mvu)\.sv'; then exit 1; fi
	@echo "lint: rtl/soc.sv and rtl/mvu.sv clean under -Wall"

soc-test: fw
	$(VERILATOR) $(VFLAGS) -Wno-lint -Wno-style --top-module tb_soc -Mdir $(B)/obj_soc \
	      $(RTL3P) rtl/mvu.sv rtl/soc.sv tb/tb_soc.sv -o tb_soc > $(B)/verilate-soc.log 2>&1 \
	      || (cat $(B)/verilate-soc.log; false)
	$(B)/obj_soc/tb_soc +firmware=$(B)/fw.hex +uartlog=$(B)/rtl.log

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
mvu-gatelevel: $(B)/mvu_vectors.txt
	yosys -q -s synth/mvu_netlist.ys > $(B)/mvu-netlist-synth.log 2>&1
	$(VERILATOR) --binary --timing -Wno-fatal -Wno-lint -Wno-style -O2 -j 4 --top-module tb_mvu \
	      -Mdir $(B)/obj_mvu_gl $(B)/mvu_netlist.v tb/tb_mvu.sv -o tb_mvu > $(B)/verilate-mvu-gl.log 2>&1
	$(B)/obj_mvu_gl/tb_mvu +vectors=$(B)/mvu_vectors.txt +random=300 | grep TB_MVU

ci: golden fw lint systemc systemc-negative renode-test mvu-test mvu-negative soc-test logs-match \
    synth mvu-gatelevel

clean:
	rm -rf build
