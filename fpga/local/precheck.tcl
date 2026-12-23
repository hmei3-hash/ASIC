# Free pre-check with Vivado Standard 2025.2, before any paid build. VU47P needs the full license, so
# this uses XCKU5P: same family (UltraScale+), same speed grade (-2), and it has UltraRAM. It finds
# synthesis errors, wrong RAM or DSP inference and long logic paths. It does NOT give the Fmax or the
# utilization on F2: the VU47P is much larger, has three dies, and shares its area with the AWS shell.
#
#   vivado -mode batch -source local/precheck.tcl -tclargs <top> <clk_dut MHz> <source glob> ...
#   for example: ... -tclargs smoke_top 250 rtl/common/*.sv rtl/smoke/*.sv
set root [file normalize [file dirname [info script]]/..]
set top  [lindex $argv 0]
set mhz  [lindex $argv 1]
set out  $root/build/precheck/$top
file mkdir $out
set_part xcku5p-ffvb676-2-e
foreach pattern [lrange $argv 2 end] {
    set files [glob -nocomplain -directory $root $pattern]
    if {$files eq ""} { set files [glob $pattern] }
    read_verilog -sv $files
}
synth_design -mode out_of_context -top $top -flatten_hierarchy rebuilt
create_clock -name clk_main -period 4.0 [get_ports clk_main]
create_clock -name clk_dut  -period [expr {1000.0 / $mhz}] [get_ports clk_dut]
set_clock_groups -asynchronous -group clk_main -group clk_dut
opt_design
place_design
phys_opt_design
route_design
report_timing_summary -file $out/timing_summary.rpt
report_utilization -hierarchical -file $out/utilization_hier.rpt
report_cdc -details -file $out/cdc.rpt
report_timing -from [get_clocks clk_dut] -to [get_clocks clk_dut] -max_paths 20 -file $out/dut_paths.rpt
write_checkpoint -force $out/routed.dcp
set wns [get_property SLACK [get_timing_paths -from [get_clocks clk_dut] -to [get_clocks clk_dut] -setup -max_paths 1]]
puts "PRECHECK $top on xcku5p-2 (not F2): clk_dut target $mhz MHz, slack $wns ns, about [format %.0f [expr {1000.0 / (1000.0 / $mhz - $wns)}]] MHz"
