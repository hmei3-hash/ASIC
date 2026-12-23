# Runs sim/tb_smoke.sv in the free Vivado simulator, on Windows or Linux, from any directory:
#   vivado -mode batch -source local/xsim.tcl
set root [file normalize [file dirname [info script]]/..]
file mkdir $root/build/xsim
cd $root/build/xsim
create_project -in_memory -part xcku5p-ffvb676-2-e
exec xvlog -sv {*}[glob $root/rtl/common/*.sv $root/rtl/smoke/*.sv] $root/sim/tb_smoke.sv >@stdout
exec xelab tb_smoke -s tb_smoke -timescale 1ns/1ps >@stdout
set log [exec xsim tb_smoke -runall]
puts $log
if {![string match "*tb_smoke: PASS*" $log]} { puts "XSIM FAILED"; exit 1 }
puts "XSIM OK"
