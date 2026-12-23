# Clock domain crossings of rtl/common. clk_dut is derived from clk_main, so without these lines
# Vivado would time the crossings as if they were synchronous. The payload of a crossing is stable
# for at least two cycles of the receiving clock before it is used, 4 ns of data path is safe up to
# 450 MHz. The timing report after routing must show no other path between the two clocks.
set_max_delay -datapath_only 4.0 -from [get_clocks -of_objects [get_pins -hier -filter {NAME =~ *u_core/u_axil/x_req_reg/C}]] -to [get_pins -hier -filter {NAME =~ *u_core/u_bus/u_req/s0_reg/D}]
set_max_delay -datapath_only 4.0 -from [get_clocks -of_objects [get_pins -hier -filter {NAME =~ *u_core/u_axil/x_req_reg/C}]] -to [get_pins -hier -filter {NAME =~ *u_core/u_win/s0_reg/D}]
set_max_delay -datapath_only 4.0 -from [get_clocks -of_objects [get_pins -hier -filter {NAME =~ *u_core/dut_run_reg/C}]] -to [get_pins -hier -filter {NAME =~ *u_core/u_axil/u_ack/s0_reg/D}]
set_max_delay -datapath_only 4.0 -from [get_cells -hier -regexp {.*u_core/u_axil/(addr|wdata|we)_reg.*}] -to [get_cells -hier -regexp {.*u_core/u_bus/bus_(addr|wdata|we)_reg.*}]
set_max_delay -datapath_only 4.0 -from [get_cells -hier -regexp {.*u_core/(u_bus/x_rdata|meas_cnt)_reg.*}] -to [get_cells -hier -regexp {.*u_core/u_axil/s_rdata_reg.*}]
