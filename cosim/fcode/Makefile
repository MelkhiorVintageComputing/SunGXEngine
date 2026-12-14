# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# The FCode PROM for QEMU's SBus GX (gx.fth), with toke (fcode-utils):
#
#   make -C cosim/fcode [MODE=1152x900x66] [VMSIZE=4]
#
# gives work/fcode/gx-$(MODE)-$(VMSIZE)M.bin, for QEMU's -global
# cg6.romfile= (cosim/ss5-console.py --rom, cosim/run-cosim.py --rom).

HERE  := $(dir $(lastword $(MAKEFILE_LIST)))
ROOT  := $(abspath $(HERE)/../..)
WORK  ?= $(ROOT)/work
TOKE  ?= toke

MODE   ?= 1152x900x66
VMSIZE ?= 4

DIR := $(WORK)/fcode/$(MODE)-$(VMSIZE)M
ROM := $(WORK)/fcode/gx-$(MODE)-$(VMSIZE)M.bin

.PHONY: all clean
all: $(ROM)

$(DIR)/params.fth: $(HERE)mode.py $(HERE)Makefile
	@mkdir -p $(DIR)
	python3 $(HERE)mode.py $(MODE) $(VMSIZE) > $@.tmp && mv $@.tmp $@

$(ROM): $(HERE)gx.fth $(DIR)/params.fth
	# fload finds params.fth in the current directory
	cd $(DIR) && $(TOKE) -o $@ $(abspath $(HERE))/gx.fth
	@echo "$@: $$(stat -c %s $@) bytes"

clean:
	rm -rf $(WORK)/fcode
