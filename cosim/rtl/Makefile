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
# MEM_DW, VRAM_LOG2, HAS_POLY, HAS_TEC_XFORM, FBC_REV and DBUF as the top-level
# Makefile's; FBC_REV=11 VRAM_LOG2=22 is the SPARCstation 5's TurboGX+.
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
HAS_TEC_XFORM ?= 0       # 1: the TEC transforms (QEMU's only stores; doc/errata.md #16)
FBC_REV   ?= 1           # 11: the SPARCstation 5's TurboGX+ (with VRAM_LOG2=22)
DBUF      ?= 0           # QEMU's GX has one buffer
OBJDIR  := $(WORK)/rtl-build-dw$(MEM_DW)-v$(strip $(VRAM_LOG2))-p$(HAS_POLY)-t$(strip $(HAS_TEC_XFORM))-r$(strip $(FBC_REV))-d$(strip $(DBUF))
LIBDIR  := $(WORK)/lib
BINDIR  := $(WORK)/bin

LIB      := $(LIBDIR)/libgxertl.so
SELFTEST := $(BINDIR)/gxe-rtl-selftest

RTL_DIR := $(ROOT)/src
TB_CPP  := $(ROOT)/tb/cpp
GX_DOC  := $(ROOT)/Inputs/doc/SunGX_Analysis/generated
RTL     := $(RTL_DIR)/gxe_pkg.sv $(RTL_DIR)/gxe_fifo.sv $(RTL_DIR)/gxe_tec_fpu.sv $(RTL_DIR)/gxe_tec.sv \
           $(RTL_DIR)/gxe_fbc.sv $(RTL_DIR)/gxe_sys.sv \
           $(RTL_DIR)/gxe_edge.sv $(RTL_DIR)/gxe_engine.sv $(RTL_DIR)/gxe_wbm.sv $(RTL_DIR)/gxe_litedram.sv $(RTL_DIR)/gxe_top.sv
TOP_SV  := $(ROOT)/tb/sv/tb_top.sv

# Only the parts of the testbench that are not about testing.
TB_SRCS := $(TB_CPP)/sim.cpp $(TB_CPP)/wb.cpp $(TB_CPP)/util.cpp

CXXFLAGS := -std=c++14 -O2 -Wall -Wno-unused-parameter -Wno-sign-compare -faligned-new -fPIC \
            -I$(TB_CPP) -I$(HERE) -I$(OBJDIR) -I$(GX_DOC) \
            -DMEM_DW=$(MEM_DW) -DVRAM_LOG2=$(strip $(VRAM_LOG2)) -DHAS_POLY=$(HAS_POLY) \
            -DFBC_REV=$(strip $(FBC_REV)) -DDBUF=$(strip $(DBUF))

VFLAGS := --cc -Wall --top-module tb_top \
          -GMEM_DW=$(MEM_DW) -GVRAM_LOG2=$(strip $(VRAM_LOG2)) -GHAS_SYS_REGS=1\'b0 -GHAS_POLY=1\'b$(HAS_POLY) \
          -GHAS_TEC_XFORM=1\'b$(strip $(HAS_TEC_XFORM)) -GFBC_REV=4\'d$(strip $(FBC_REV)) -GDBUF=1\'b$(strip $(DBUF)) \
          -Mdir $(OBJDIR) -CFLAGS "$(CXXFLAGS)"

VINC := $(shell $(VERILATOR) --getenv VERILATOR_ROOT)/include

.PHONY: all check clean FORCE

all: $(LIB)

$(OBJDIR)/Vtb_top__ALL.a: $(RTL) $(TOP_SV) $(HERE)Makefile
	@mkdir -p $(OBJDIR)
	$(VERILATOR) $(VFLAGS) $(RTL) $(TOP_SV)
	$(MAKE) -C $(OBJDIR) -f Vtb_top.mk

# Every configuration builds the same library: a stamp of the last one
# rebuilds it when the configuration changes.
CFG      := dw$(MEM_DW) v$(strip $(VRAM_LOG2)) p$(HAS_POLY) t$(strip $(HAS_TEC_XFORM)) r$(strip $(FBC_REV)) d$(strip $(DBUF))
CFGSTAMP := $(LIBDIR)/libgxertl.cfg

$(CFGSTAMP): FORCE
	@mkdir -p $(LIBDIR)
	@echo "$(CFG)" | cmp -s - $@ || echo "$(CFG)" > $@

$(LIB): $(OBJDIR)/Vtb_top__ALL.a $(HERE)gxe_rtl.cpp $(HERE)gxe_rtl.h $(TB_SRCS) $(CFGSTAMP)
	@mkdir -p $(LIBDIR)
	$(CXX) $(CXXFLAGS) -shared -o $@ \
	    $(HERE)gxe_rtl.cpp $(TB_SRCS) \
	    $(VINC)/verilated.cpp $(VINC)/verilated_threads.cpp $(VINC)/verilated_vcd_c.cpp \
	    -I$(VINC) -I$(VINC)/vltstd \
	    $(OBJDIR)/Vtb_top__ALL.a -pthread -latomic

$(SELFTEST): $(LIB) $(HERE)selftest.cpp $(OBJDIR)/Vtb_top__ALL.a $(TB_CPP)/ref_gx.cpp $(TB_CPP)/ref_tec.cpp $(HERE)Makefile
	@mkdir -p $(BINDIR)
	$(CXX) $(CXXFLAGS) -o $@ $(HERE)selftest.cpp $(TB_CPP)/ref_gx.cpp $(TB_CPP)/ref_tec.cpp $(TB_CPP)/util.cpp -ldl

check: $(SELFTEST)
	$(SELFTEST) $(LIB) $(WORK)/traces

clean:
	rm -rf $(OBJDIR) $(LIB) $(SELFTEST)
