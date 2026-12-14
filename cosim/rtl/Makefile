# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Build the Verilated engine into a shared library QEMU's cg6 can dlopen
# (after RD5480's cosim/rtl/Makefile), and a self test that drives it through
# dlopen with no QEMU in the loop.
#
#   make          work/lib/libgxertl.so
#   make check    build and run the self test: do this first when the guest
#                 misbehaves, because it has one unknown instead of three
#   make clean
#
# Not reachable from the top-level Makefile's test targets: nothing in src/
# or tb/ depends on the co-simulation.

VERILATOR ?= verilator

HERE    := $(dir $(abspath $(lastword $(MAKEFILE_LIST))))
ROOT    := $(abspath $(HERE)../..)
WORK    ?= $(ROOT)/work
MEM_DW    ?= 64
VRAM_LOG2 ?= 20          # QEMU's GX has 1 MiB
HAS_POLY  ?= 1
OBJDIR  := $(WORK)/rtl-build-dw$(MEM_DW)-p$(HAS_POLY)
LIBDIR  := $(WORK)/lib
BINDIR  := $(WORK)/bin

LIB      := $(LIBDIR)/libgxertl.so
SELFTEST := $(BINDIR)/gxe-rtl-selftest

RTL_DIR := $(ROOT)/src
TB_CPP  := $(ROOT)/tb/cpp
GX_DOC  := $(ROOT)/Inputs/doc/SunGX_Analysis/generated
RTL     := $(RTL_DIR)/gxe_pkg.sv $(RTL_DIR)/gxe_fifo.sv $(RTL_DIR)/gxe_fbc.sv $(RTL_DIR)/gxe_sys.sv \
           $(RTL_DIR)/gxe_edge.sv $(RTL_DIR)/gxe_engine.sv $(RTL_DIR)/gxe_wbm.sv $(RTL_DIR)/gxe_litedram.sv $(RTL_DIR)/gxe_top.sv
TOP_SV  := $(ROOT)/tb/sv/tb_top.sv

# Only the parts of the testbench that are not about testing.
TB_SRCS := $(TB_CPP)/sim.cpp $(TB_CPP)/wb.cpp $(TB_CPP)/util.cpp

CXXFLAGS := -std=c++14 -O2 -Wall -Wno-unused-parameter -Wno-sign-compare -faligned-new -fPIC \
            -I$(TB_CPP) -I$(HERE) -I$(OBJDIR) -I$(GX_DOC) \
            -DMEM_DW=$(MEM_DW) -DVRAM_LOG2=$(strip $(VRAM_LOG2)) -DHAS_POLY=$(HAS_POLY)

VFLAGS := --cc -Wall --top-module tb_top \
          -GMEM_DW=$(MEM_DW) -GVRAM_LOG2=$(strip $(VRAM_LOG2)) -GHAS_SYS_REGS=1\'b0 -GHAS_POLY=1\'b$(HAS_POLY) \
          -Mdir $(OBJDIR) -CFLAGS "$(CXXFLAGS)"

VINC := $(shell $(VERILATOR) --getenv VERILATOR_ROOT)/include

.PHONY: all check clean

all: $(LIB)

$(OBJDIR)/Vtb_top__ALL.a: $(RTL) $(TOP_SV) $(HERE)Makefile
	@mkdir -p $(OBJDIR)
	$(VERILATOR) $(VFLAGS) $(RTL) $(TOP_SV)
	$(MAKE) -C $(OBJDIR) -f Vtb_top.mk

$(LIB): $(OBJDIR)/Vtb_top__ALL.a $(HERE)gxe_rtl.cpp $(HERE)gxe_rtl.h $(TB_SRCS)
	@mkdir -p $(LIBDIR)
	$(CXX) $(CXXFLAGS) -shared -o $@ \
	    $(HERE)gxe_rtl.cpp $(TB_SRCS) \
	    $(VINC)/verilated.cpp $(VINC)/verilated_threads.cpp $(VINC)/verilated_vcd_c.cpp \
	    -I$(VINC) -I$(VINC)/vltstd \
	    $(OBJDIR)/Vtb_top__ALL.a -pthread -latomic

$(SELFTEST): $(LIB) $(HERE)selftest.cpp $(OBJDIR)/Vtb_top__ALL.a $(TB_CPP)/ref_gx.cpp $(HERE)Makefile
	@mkdir -p $(BINDIR)
	$(CXX) $(CXXFLAGS) -o $@ $(HERE)selftest.cpp $(TB_CPP)/ref_gx.cpp $(TB_CPP)/util.cpp -ldl

check: $(SELFTEST)
	$(SELFTEST) $(LIB) $(WORK)/traces

clean:
	rm -rf $(OBJDIR) $(LIB) $(SELFTEST)
