# Added after routing: reports for results/builds. A script that turns them into tables does not exist yet.
set rpt ${reports_dir}/${CL}.${TAG}
report_timing_summary -delay_type min_max -max_paths 10 -file ${rpt}.timing_summary.rpt
report_utilization -cells [get_cells WRAPPER/CL] -hierarchical -hierarchical_depth 6 -file ${rpt}.utilization_hier.rpt
report_utilization -cells [get_cells WRAPPER/CL] -file ${rpt}.utilization.rpt
report_cdc -details -file ${rpt}.cdc.rpt
report_power -file ${rpt}.power.rpt
set dut_clk [get_clocks -of_objects [get_pins -hier -filter {NAME =~ *u_core/dut_run_reg/C}]]
report_timing -from $dut_clk -to $dut_clk -delay_type max -max_paths 20 -nworst 1 -input_pins -file ${rpt}.dut_paths.rpt
set f [open ${rpt}.metrics.txt w]
puts $f "dut_period_ns [get_property PERIOD $dut_clk]"
puts $f "dut_wns_ns [get_property SLACK [get_timing_paths -from $dut_clk -to $dut_clk -setup -max_paths 1]]"
puts $f "dut_whs_ns [get_property SLACK [get_timing_paths -from $dut_clk -to $dut_clk -hold -max_paths 1]]"
puts $f "all_wns_ns [get_property SLACK [get_timing_paths -setup -max_paths 1]]"
puts $f "all_whs_ns [get_property SLACK [get_timing_paths -hold -max_paths 1]]"
puts $f "vivado [version -short]"
close $f
