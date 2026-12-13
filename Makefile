# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# SunGXEngine: build and regression.  Shape taken from RD5480 (and Wish7990).
#
#   make              build the testbench
#   make test         build and run the whole regression
#   make test T=reg   only the tests whose name contains "reg"
#   make test FLAGS=-v  show notes, and why pending tests fail
#   make test MEM_DW=128 VRAM_LOG2=22
#   make test-all     every configuration in TEST_ALL
#   make wave T=...   run with tracing -> build/waves/<test>.vcd
#   make list         list the registered tests
#   make lint         Verilator lint, -Wall, must stay silent
#   make lint-icarus  Icarus parse check
#   make synth        Yosys elaboration check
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
HAS_POLY     ?= 0
ifeq ($(filter $(MEM_DW),64 128),)
$(error MEM_DW must be 64 or 128)
endif
ifeq ($(filter $(VRAM_LOG2),20 21 22),)
$(error VRAM_LOG2 must be 20, 21 or 22)
endif

GX_DOC := Inputs/doc/SunGX_Analysis/generated

TOP    := tb_top
BUILD  := build
CFG    := dw$(MEM_DW)_v$(VRAM_LOG2)$(if $(filter-out 32,$(CHUNK)),_c$(CHUNK))$(if $(filter 0,$(HAS_SYS_REGS)),_nosys)$(if $(filter 1,$(HAS_POLY)),_poly)
OBJDIR := $(BUILD)/obj_dir_$(CFG)
BIN    := $(OBJDIR)/gxe_tb
LAYOUT := $(BUILD)/gx_layout.csv

RTL_DIR := src
TB_CPP  := tb/cpp

RTL    := $(RTL_DIR)/gxe_pkg.sv \
          $(RTL_DIR)/gxe_fifo.sv \
          $(RTL_DIR)/gxe_fbc.sv \
          $(RTL_DIR)/gxe_sys.sv \
          $(RTL_DIR)/gxe_engine.sv \
          $(RTL_DIR)/gxe_wbm.sv \
          $(RTL_DIR)/gxe_top.sv
TB_SV  := tb/sv/tb_top.sv
CPP_SRCS := $(wildcard $(TB_CPP)/*.cpp) $(wildcard $(TB_CPP)/tests/*.cpp)
CPP_HDRS := $(wildcard $(TB_CPP)/*.h)

SYNTH_TOPS    := gxe_fifo gxe_fbc gxe_sys
SYNTH_TOPS_DW := gxe_engine gxe_wbm gxe_top

T     ?=
FLAGS ?=

GEN := -GMEM_DW=$(MEM_DW) -GVRAM_LOG2=$(VRAM_LOG2) -GCHUNK=$(CHUNK) \
       -GHAS_SYS_REGS=1\'b$(HAS_SYS_REGS) -GHAS_POLY=1\'b$(HAS_POLY)
VFLAGS := --cc --exe --build --trace -Wall \
          --top-module $(TOP) $(GEN) -Mdir $(OBJDIR) -o gxe_tb \
          -CFLAGS "-I$(CURDIR)/$(TB_CPP) -I$(CURDIR)/$(GX_DOC) -DMEM_DW=$(MEM_DW) -DVRAM_LOG2=$(VRAM_LOG2) -DCHUNK=$(CHUNK) -DHAS_SYS_REGS=$(HAS_SYS_REGS) -DHAS_POLY=$(HAS_POLY) -DGXE_LAYOUT='\"$(CURDIR)/$(LAYOUT)\"' -O2 -std=c++14 -Wall -Wno-unused-parameter"

.PHONY: all test test-all wave lint lint-icarus synth list clean

all: $(BIN) $(LAYOUT)

$(LAYOUT): $(GX_DOC)/gx-registers.json scripts/gxlayout.py
	@mkdir -p $(BUILD)
	$(PYTHON) -I scripts/gxlayout.py $< > $@

$(BIN): $(RTL) $(TB_SV) $(CPP_SRCS) $(CPP_HDRS) Makefile
	@mkdir -p $(BUILD)
	$(VERILATOR) $(VFLAGS) $(RTL) $(TB_SV) $(addprefix $(CURDIR)/,$(CPP_SRCS))

test: $(BIN) $(LAYOUT)
	$(BIN) $(FLAGS) $(T)

# port:MEM_DW:VRAM_LOG2:CHUNK:HAS_SYS_REGS:HAS_POLY
TEST_ALL := 64:20:32:1:0 128:20:32:1:0 64:22:32:1:0 128:21:16:1:0 128:20:32:0:0 64:20:8:1:0

test-all:
	@mkdir -p $(BUILD); for c in $(TEST_ALL); do \
	  IFS=: read dw v ch sys poly <<< "$$c"; \
	  log=$(BUILD)/test-dw$${dw}_v$${v}_c$${ch}_s$${sys}_p$${poly}.log; \
	  printf '%-70s ' "MEM_DW=$$dw VRAM_LOG2=$$v CHUNK=$$ch HAS_SYS_REGS=$$sys HAS_POLY=$$poly"; \
	  if $(MAKE) --no-print-directory test MEM_DW=$$dw VRAM_LOG2=$$v CHUNK=$$ch \
	       HAS_SYS_REGS=$$sys HAS_POLY=$$poly FLAGS="$(FLAGS) --no-colour" T="$(T)" > $$log 2>&1; then \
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
	  g="-GMEM_DW=$$dw -GVRAM_LOG2=$$v -GCHUNK=$$ch -GHAS_SYS_REGS=1'b$$sys"; \
	  $(VERILATOR) --lint-only -Wall $$g --top-module gxe_top $(RTL) || exit 1; \
	  $(VERILATOR) --lint-only -Wall $$g --top-module $(TOP) $(RTL) $(TB_SV) || exit 1; \
	done; done; done; done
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

clean:
	rm -rf $(BUILD)
