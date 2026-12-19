# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# SunGXEngine: build and regression.  Shape taken from RD5480 (and Wish7990).
#
#   make              build the testbench
#   make test         build and run the whole regression
#   make test T=reg   only the tests whose name contains "reg"
#   make test FLAGS=-v  show notes, and why pending tests fail
#   make test MEM_DW=128 VRAM_LOG2=22
#   make test MEM_PORT=litedram   the VRAM over a LiteDRAM native port
#   make test DBUF=1 VRAM_LOG2=21  two buffers (each half the VRAM)
#   make test VRAM_LOG2=23 FBC_REV=11  8 MiB, the most an SBus GX's map holds
#   make test HAS_TEC_XFORM=1      the TEC transform pipeline
#   make test FBC_REV=11           a single-chip GX (TurboGX: TGX; 5-8: LSC)
#   make test-all     every configuration in TEST_ALL
#   make wave T=...   run with tracing -> build/waves/<test>.vcd
#   make list         list the registered tests
#   make lint         Verilator lint, -Wall, must stay silent
#   make lint-icarus  Icarus parse check
#   make synth        Yosys elaboration check
#   make qemu        build QEMU with the cg6 model under work/
#   make traces      record the QEMU traces the trace_ tests replay
#   make litex-probe the LiteX wrapper elaborated in a LiteX SoC (LITEX_PYTHON)
#   make clean
#
# Source scripts/env.sh first: it caps parallelism for the shared host.

SHELL := /bin/bash

VERILATOR ?= verilator
IVERILOG  ?= iverilog
YOSYS     ?= yosys
PYTHON    ?= python3

MEM_DW       ?= 64
VRAM_LOG2    ?= 20
CHUNK        ?= 32
HAS_SYS_REGS ?= 1
HAS_POLY     ?= 1
DBUF         ?= 0
HAS_TEC_XFORM ?= 0
FBC_REV      ?= 1
RTY_CLKS     ?= 0
MEM_PORT     ?= wishbone
ifeq ($(filter $(MEM_PORT),wishbone litedram),)
$(error MEM_PORT must be wishbone or litedram)
endif
LITEDRAM := $(if $(filter litedram,$(MEM_PORT)),1,0)
ifeq ($(filter $(MEM_DW),64 128),)
$(error MEM_DW must be 64 or 128)
endif
ifeq ($(filter $(VRAM_LOG2),20 21 22 23),)
$(error VRAM_LOG2 must be 20, 21, 22 or 23)
endif

GX_DOC := Inputs/doc/SunGX_Analysis/generated

TOP    := tb_top
BUILD  := build
CFG    := dw$(MEM_DW)_v$(VRAM_LOG2)$(if $(filter-out 32,$(CHUNK)),_c$(CHUNK))$(if $(filter 0,$(HAS_SYS_REGS)),_nosys)$(if $(filter 0,$(HAS_POLY)),_nopoly)$(if $(filter-out 0,$(RTY_CLKS)),_rty$(RTY_CLKS))$(if $(filter 1,$(LITEDRAM)),_ldr)$(if $(filter 1,$(DBUF)),_dbuf)$(if $(filter 1,$(HAS_TEC_XFORM)),_tec)$(if $(filter-out 1,$(FBC_REV)),_r$(FBC_REV))
OBJDIR := $(BUILD)/obj_dir_$(CFG)
BIN    := $(OBJDIR)/gxe_tb
LAYOUT := $(BUILD)/gx_layout.csv

RTL_DIR := src
TB_CPP  := tb/cpp

RTL    := $(RTL_DIR)/gxe_pkg.sv \
          $(RTL_DIR)/gxe_fifo.sv \
          $(RTL_DIR)/gxe_tec_fpu.sv \
          $(RTL_DIR)/gxe_tec.sv \
          $(RTL_DIR)/gxe_fbc.sv \
          $(RTL_DIR)/gxe_sys.sv \
          $(RTL_DIR)/gxe_edge.sv \
          $(RTL_DIR)/gxe_engine.sv \
          $(RTL_DIR)/gxe_wbm.sv \
          $(RTL_DIR)/gxe_litedram.sv \
          $(RTL_DIR)/gxe_top.sv
TB_SV  := tb/sv/tb_top.sv
CPP_SRCS := $(wildcard $(TB_CPP)/*.cpp) $(wildcard $(TB_CPP)/tests/*.cpp)
CPP_HDRS := $(wildcard $(TB_CPP)/*.h)

SYNTH_TOPS    := gxe_fifo gxe_tec gxe_fbc gxe_sys gxe_edge
SYNTH_TOPS_DW := gxe_engine gxe_wbm gxe_litedram gxe_top

T     ?=
FLAGS ?=

GEN := -GMEM_DW=$(MEM_DW) -GVRAM_LOG2=$(VRAM_LOG2) -GCHUNK=$(CHUNK) \
       -GHAS_SYS_REGS=1\'b$(HAS_SYS_REGS) -GHAS_POLY=1\'b$(HAS_POLY) -GRTY_CLKS=$(RTY_CLKS) \
       -GLITEDRAM=1\'b$(LITEDRAM) -GDBUF=1\'b$(DBUF) -GHAS_TEC_XFORM=1\'b$(HAS_TEC_XFORM) -GFBC_REV=4\'d$(FBC_REV)
VFLAGS := --cc --exe --build --trace -Wall \
          --top-module $(TOP) $(GEN) -Mdir $(OBJDIR) -o gxe_tb \
          -CFLAGS "-I$(CURDIR)/$(TB_CPP) -I$(CURDIR)/$(GX_DOC) -DMEM_DW=$(MEM_DW) -DVRAM_LOG2=$(VRAM_LOG2) -DCHUNK=$(CHUNK) -DHAS_SYS_REGS=$(HAS_SYS_REGS) -DHAS_POLY=$(HAS_POLY) -DRTY_CLKS=$(RTY_CLKS) -DLITEDRAM=$(LITEDRAM) -DDBUF=$(DBUF) -DHAS_TEC_XFORM=$(HAS_TEC_XFORM) -DFBC_REV=$(FBC_REV) -DGXE_LAYOUT='\"$(CURDIR)/$(LAYOUT)\"' -DGXE_TRACES='\"$(CURDIR)/work/traces\"' -O2 -std=c++14 -Wall -Wno-unused-parameter"

.PHONY: all test test-all wave lint lint-icarus synth list clean qemu traces litex-probe cosim ooc

all: $(BIN) $(LAYOUT)

$(LAYOUT): $(GX_DOC)/gx-registers.json scripts/gxlayout.py
	@mkdir -p $(BUILD)
	$(PYTHON) -I scripts/gxlayout.py $< > $@

$(BIN): $(RTL) $(TB_SV) $(CPP_SRCS) $(CPP_HDRS) Makefile
	@mkdir -p $(BUILD)
	$(VERILATOR) $(VFLAGS) $(RTL) $(TB_SV) $(addprefix $(CURDIR)/,$(CPP_SRCS))

test: $(BIN) $(LAYOUT)
	$(BIN) $(FLAGS) $(T)

# MEM_DW:VRAM_LOG2:CHUNK:HAS_SYS_REGS:HAS_POLY:RTY_CLKS:MEM_PORT (w or l):DBUF:HAS_TEC_XFORM:FBC_REV
TEST_ALL := 64:20:32:1:1:0:w:0:0:1 128:20:32:1:1:0:w:0:0:1 64:22:32:1:1:0:w:0:0:1 128:21:16:1:1:0:w:0:0:1 \
            128:20:32:0:1:0:w:0:0:1 64:20:8:1:1:0:w:0:0:1 64:20:32:1:1:40:w:0:0:1 64:20:32:1:0:0:w:0:0:1 \
            128:20:32:0:0:40:w:0:0:1 64:20:32:1:1:0:l:0:0:1 128:22:32:1:1:0:l:0:0:1 128:20:32:0:1:0:l:0:0:1 \
            64:20:8:1:0:40:l:0:0:1 64:21:32:1:1:0:w:1:0:1 128:22:8:0:1:0:l:1:0:1 128:21:32:1:0:0:w:1:0:1 \
            64:20:32:1:1:0:w:0:1:1 128:21:16:0:1:40:l:1:1:1 64:20:8:1:0:0:w:0:1:1 \
            64:20:32:1:1:0:w:0:0:11 128:22:32:1:1:0:l:1:0:11 64:21:32:0:1:40:w:1:0:6 \
            64:23:32:1:1:0:w:0:0:11 128:23:16:0:1:0:l:1:0:11

test-all:
	@mkdir -p $(BUILD); for c in $(TEST_ALL); do \
	  IFS=: read dw v ch sys poly rty port db tx rev <<< "$$c"; \
	  mp=$$([ "$$port" = l ] && echo litedram || echo wishbone); \
	  log=$(BUILD)/test-dw$${dw}_v$${v}_c$${ch}_s$${sys}_p$${poly}_r$${rty}_$${port}_d$${db}_t$${tx}_rev$${rev}.log; \
	  printf '%-110s ' "MEM_DW=$$dw VRAM_LOG2=$$v CHUNK=$$ch HAS_SYS_REGS=$$sys HAS_POLY=$$poly RTY_CLKS=$$rty MEM_PORT=$$mp DBUF=$$db HAS_TEC_XFORM=$$tx FBC_REV=$$rev"; \
	  if $(MAKE) --no-print-directory test MEM_DW=$$dw VRAM_LOG2=$$v CHUNK=$$ch \
	       HAS_SYS_REGS=$$sys HAS_POLY=$$poly RTY_CLKS=$$rty MEM_PORT=$$mp DBUF=$$db HAS_TEC_XFORM=$$tx FBC_REV=$$rev \
	       FLAGS="$(FLAGS) --no-colour" T="$(T)" > $$log 2>&1; then \
	    tail -n 1 $$log; \
	  else \
	    echo "FAILED, see $$log"; tail -n 20 $$log; exit 1; \
	  fi; \
	done

wave: $(BIN) $(LAYOUT)
	$(BIN) --trace $(FLAGS) $(T)
	@echo "waveforms in $(BUILD)/waves/"

list: $(BIN)
	@$(BIN) --list

lint:
	@for dw in 64 128; do for v in 20 22; do for ch in 8 32; do for sys in 0 1; do \
	  g="-GMEM_DW=$$dw -GVRAM_LOG2=$$v -GCHUNK=$$ch -GHAS_SYS_REGS=1'b$$sys -GRTY_CLKS=$$((sys * 40)) -GHAS_POLY=1'b$$((ch / 32)) -GLITEDRAM=1'b$$((v / 22)) -GDBUF=1'b$$(((dw / 64 + ch / 8) % 2)) -GHAS_TEC_XFORM=1'b$$(((v / 22 + sys) % 2)) -GFBC_REV=4'd$$(( (dw / 64 + v / 22 + ch / 8 + sys) % 2 ? 11 : 1 ))"; \
	  $(VERILATOR) --lint-only -Wall $$g --top-module gxe_top $(RTL) || exit 1; \
	  $(VERILATOR) --lint-only -Wall $$g --top-module $(TOP) $(RTL) $(TB_SV) || exit 1; \
	done; done; done; done
	@for g in "-GVRAM_LOG2=23 -GFBC_REV=4'd11" "-GVRAM_LOG2=23 -GMEM_DW=128 -GDBUF=1'b1 -GLITEDRAM=1'b1 -GFBC_REV=4'd11"; do \
	  $(VERILATOR) --lint-only -Wall $$g --top-module gxe_top $(RTL) || exit 1; \
	  $(VERILATOR) --lint-only -Wall $$g --top-module $(TOP) $(RTL) $(TB_SV) || exit 1; \
	done
	@echo "lint clean"

lint-icarus:
	$(IVERILOG) -g2012 -t null -o /dev/null $(RTL) $(TB_SV)

synth:
	@mkdir -p $(BUILD); for top in $(SYNTH_TOPS); do \
	  printf '%-16s             ' "$$top"; \
	  if $(YOSYS) -q -p "read_verilog -sv $(RTL); hierarchy -check -top $$top; proc; opt" \
	       > $(BUILD)/synth-$$top.log 2>&1; then echo "elaborates"; \
	  else echo "FAILED"; cat $(BUILD)/synth-$$top.log; exit 1; fi; \
	done
	@for top in $(SYNTH_TOPS_DW); do for dw in 64 128; do \
	  printf '%-16s MEM_DW=%-4s ' "$$top" "$$dw"; \
	  if $(YOSYS) -q -p "read_verilog -sv $(RTL); chparam -set MEM_DW $$dw $$top; hierarchy -check -top $$top; proc; opt" \
	       > $(BUILD)/synth-$$top-$$dw.log 2>&1; then echo "elaborates"; \
	  else echo "FAILED"; cat $(BUILD)/synth-$$top-$$dw.log; exit 1; fi; \
	done; done
	@for dw in 64 128; do \
	  printf '%-16s MEM_DW=%-4s ' gxe_top "$$dw"; \
	  if $(YOSYS) -q -p "read_verilog -sv $(RTL); chparam -set MEM_DW $$dw -set LITEDRAM 1 gxe_top; hierarchy -check -top gxe_top; proc; opt" \
	       > $(BUILD)/synth-gxe_top-$$dw-ldr.log 2>&1; then echo "elaborates (LITEDRAM=1)"; \
	  else echo "FAILED"; cat $(BUILD)/synth-gxe_top-$$dw-ldr.log; exit 1; fi; \
	  printf '%-16s MEM_DW=%-4s ' gxe_top "$$dw"; \
	  if $(YOSYS) -q -p "read_verilog -sv $(RTL); chparam -set MEM_DW $$dw -set VRAM_LOG2 22 -set DBUF 1 gxe_top; hierarchy -check -top gxe_top; proc; opt" \
	       > $(BUILD)/synth-gxe_top-$$dw-dbuf.log 2>&1; then echo "elaborates (DBUF=1)"; \
	  else echo "FAILED"; cat $(BUILD)/synth-gxe_top-$$dw-dbuf.log; exit 1; fi; \
	  printf '%-16s MEM_DW=%-4s ' gxe_top "$$dw"; \
	  if $(YOSYS) -q -p "read_verilog -sv $(RTL); chparam -set MEM_DW $$dw -set HAS_TEC_XFORM 1 gxe_top; hierarchy -check -top gxe_top; proc; opt" \
	       > $(BUILD)/synth-gxe_top-$$dw-tec.log 2>&1; then echo "elaborates (HAS_TEC_XFORM=1)"; \
	  else echo "FAILED"; cat $(BUILD)/synth-gxe_top-$$dw-tec.log; exit 1; fi; \
	  printf '%-16s MEM_DW=%-4s ' gxe_top "$$dw"; \
	  if $(YOSYS) -q -p "read_verilog -sv $(RTL); chparam -set MEM_DW $$dw -set VRAM_LOG2 22 -set DBUF 1 -set FBC_REV 11 gxe_top; hierarchy -check -top gxe_top; proc; opt" \
	       > $(BUILD)/synth-gxe_top-$$dw-sc.log 2>&1; then echo "elaborates (FBC_REV=11)"; \
	  else echo "FAILED"; cat $(BUILD)/synth-gxe_top-$$dw-sc.log; exit 1; fi; \
	done

# QEMU with the cg6 model, under work/ (scripts/setup-qemu.sh), and the
# register traces the trace_ tests replay.
qemu:
	scripts/setup-qemu.sh

traces:
	@test -x work/qemu/build/qemu-system-m68k || { echo "run make qemu first"; exit 1; }
	$(PYTHON) scripts/qemu-trace.py work/traces/prom301 --settle 4
	$(PYTHON) scripts/qemu-trace.py work/traces/prom301-scroll --settle 2 \
	  --keys 'kb\nkb\nkb\nkb\nkb\nkb\nkb\nkb\nkb\nkb\nkb\nkb\n'
	@if [ -f work/sunos/disks/sunos411.img ]; then \
	  $(PYTHON) scripts/qemu-trace.py work/traces/openwin --disk work/sunos/disks/sunos411.img \
	    --mem 24M --settle 4 --timeout 600 \
	    --keys '@20 b sd()\n@6 root\nsetenv OPENWINHOME /usr/openwin\n@30 /usr/openwin/bin/openwin\n'; \
	else echo "no SunOS disk (cosim/setup-sunos.sh): trace_openwin will not be checked"; fi
	@# M12: the TurboGX and TurboGX+ FCode PROMs on a SPARCstation 5 (Inputs/OS)
	@if [ -f Inputs/OS/ss5.bin ] && [ -x work/qemu/build/qemu-system-sparc ]; then \
	  $(PYTHON) scripts/qemu-trace.py work/traces/tgx --card tgx --settle 5 && \
	  $(PYTHON) scripts/qemu-trace.py work/traces/tgxplus --card tgxplus --settle 5 && \
	  $(PYTHON) scripts/qemu-trace.py work/traces/tgxplus-test --card tgxplus --settle 5 \
	    --timeout 300 --keys '^stop a\n@8 words\n \n \nq\n@10 test screen\n'; \
	else echo "no Inputs/OS/ss5.bin or qemu-system-sparc: the TurboGX traces are not recorded"; fi
	@echo "trace_xgl_*: QEMU cannot draw XGL; their traces come from the RTL (cosim/README.md, XGL)"

# M5: the RTL as QEMU's FBC/TEC, compared with QEMU's own (cosim/README.md)
cosim:
	@test -x work/qemu/build/qemu-system-m68k || { echo "run make qemu first"; exit 1; }
	$(MAKE) -C cosim/rtl check
	$(PYTHON) cosim/run-cosim.py

# M1b: litex/gxe.py inside a LiteX SoC, generated, then linted with the RTL
# (no pin or width warnings on the instance allowed) and elaborated by Yosys.
LITEX_PYTHON ?= python3
litex-probe:
	@for v in 64:wb 128:wb 64:ldr 128:ldr; do \
	  IFS=: read dw port <<< "$$v"; \
	  out=$(BUILD)/litex-probe-$$dw-$$port; \
	  opt=$$([ $$port = ldr ] && echo --ldr); \
	  $(LITEX_PYTHON) litex/probe.py $$out --mem-dw $$dw $$opt > $$out.log 2>&1 || { cat $$out.log; exit 1; }; \
	  $(VERILATOR) --lint-only -Wall -Wno-fatal --top-module probe $(RTL) $$out/probe.v > $$out.lint 2>&1 || { cat $$out.lint; exit 1; }; \
	  if grep -iE '%Error|port connection|PINMISSING|PINNOTFOUND' $$out.lint; then exit 1; fi; \
	  $(YOSYS) -q -p "read_verilog -sv $(RTL) $$out/probe.v; hierarchy -check -top probe; proc; opt" \
	    > $$out.yosys 2>&1 || { cat $$out.yosys; exit 1; }; \
	  echo "MEM_DW=$$dw $$port: LiteX SoC generated, linted and elaborated"; \
	done

# Vivado out of context, -1 speed grade: Fmax and area of gxe_top.  The gate
# is 110 MHz (doc/PLAN.md D3): 9.09 ns with no slack left.  Each OOC_CFGS
# entry is PART:MEM_DW:VRAM_LOG2:HAS_SYS_REGS:HAS_POLY (the A100T as in
# Sun-3_FPGA, the A35T as in SBusFPGA); results in build/ooc/*/summary.txt.
# A run takes several minutes on 4 threads.
VIVADO_SETTINGS ?= /opt/Xilinx/2025.2/Vivado/settings64.sh
OOC_PERIOD ?= 9.09
OOC_CFGS   ?= xc7a100tfgg676-1:64:22:1:1 xc7a100tfgg676-1:128:22:1:1 \
              xc7a35tftg256-1:128:20:0:1 xc7a35tftg256-1:128:20:0:0
OOC_EXTRA  ?=                # more generics, e.g. OOC_EXTRA="CHUNK=16"

ooc:
	@for c in $(OOC_CFGS); do \
	  IFS=: read part dw v sys poly <<< "$$c"; \
	  out=$(CURDIR)/$(BUILD)/ooc/$${part}_dw$${dw}_v$${v}_s$${sys}_p$${poly}$(if $(OOC_EXTRA),_x); \
	  mkdir -p $$out; \
	  ( . $(VIVADO_SETTINGS) && cd $$out && OOC_PART=$$part \
	    vivado -mode batch -nojournal -log vivado.log \
	      -source $(CURDIR)/scripts/ooc-synth.tcl \
	      -tclargs gxe_top $(OOC_PERIOD) $$out \
	        "MEM_DW=$$dw VRAM_LOG2=$$v HAS_SYS_REGS=1'b$$sys HAS_POLY=1'b$$poly $(OOC_EXTRA)" \
	      $(addprefix $(CURDIR)/,$(RTL)) > /dev/null ) || { echo "vivado failed, see $$out/vivado.log"; exit 1; }; \
	  echo "$$part: $$(cat $$out/summary.txt)"; \
	done

clean:
	rm -rf $(BUILD)
