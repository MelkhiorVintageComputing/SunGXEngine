# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Out-of-context Vivado synthesis and implementation, for Fmax and area.
# Adapted from RD5480Blitter's scripts/ooc-synth.tcl.
#
#   vivado -mode batch -source scripts/ooc-synth.tcl \
#     -tclargs TOP PERIOD_NS OUTDIR "GENERICS" file.sv [file.sv ...]
#
# GENERICS is a space-separated list of NAME=VALUE.  The clock port is clk_i.
# OOC_PART picks the part (default the XC7A100T -1), OOC_THREADS the threads.
# Writes OUTDIR/summary.txt: top, generics, period, WNS, Fmax, and from the
# utilisation report slice LUTs (of which LUT RAM), registers, BRAM tiles
# and DSPs.

set top      [lindex $argv 0]
set period   [lindex $argv 1]
set out      [lindex $argv 2]
set generics [lindex $argv 3]
set files    [lrange $argv 4 end]
set part     [expr {[info exists ::env(OOC_PART)] ? $::env(OOC_PART) : "xc7a100tfgg676-1"}]
set_param general.maxThreads [expr {[info exists ::env(OOC_THREADS)] ? $::env(OOC_THREADS) : 4}]

file mkdir $out
foreach f $files { read_verilog -sv $f }
set gargs {}
foreach g $generics { lappend gargs -generic $g }
synth_design -top $top -part $part -mode out_of_context -flatten_hierarchy rebuilt {*}$gargs
create_clock -name clk -period $period [get_ports clk_i]
opt_design
place_design
phys_opt_design
route_design

report_utilization -file $out/util.rpt
report_utilization -hierarchical -hierarchical_depth 3 -file $out/util_hier.rpt
report_timing_summary -max_paths 20 -file $out/timing.rpt
report_timing -max_paths 30 -nworst 1 -unique_pins -sort_by group -file $out/paths.rpt

proc util_row {rpt name} {
  if {[regexp "\\|\\s*$name\\s*\\|\\s*(\[0-9.\]+)" $rpt -> n]} { return $n }
  return -1
}
set rpt   [report_utilization -return_string]
set wns   [get_property SLACK [get_timing_paths -max_paths 1 -setup]]
set luts  [util_row $rpt {Slice LUTs\*?}]
set lram  [util_row $rpt {LUT as Memory}]
set ffs   [util_row $rpt {Slice Registers}]
set bram  [util_row $rpt {Block RAM Tile}]
set dsp   [util_row $rpt {DSPs}]
set fp [open $out/summary.txt w]
puts $fp [format "top=%s generics={%s} period=%s wns=%s fmax=%.1f luts=%s (lutram %s) ffs=%s bram36=%s dsp=%s" \
  $top $generics $period $wns [expr {1000.0 / ($period - $wns)}] $luts $lram $ffs $bram $dsp]
close $fp
