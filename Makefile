RTL   := rtl/kvc_pkg.sv $(filter-out rtl/kvc_pkg.sv,$(wildcard rtl/kvc_*.sv))
KVM   := rtl/kvm_pkg.sv $(filter-out rtl/kvm_pkg.sv,$(wildcard rtl/kvm_*.sv)) rtl/kvc_fifo2.sv
WARN  := -Wall -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-PINCONNECTEMPTY -Wno-UNOPTFLAT
VFLAGS := $(WARN) --top-module kvc_top_fixed
BUILD := build
SEEDS ?= 1 2 3 4 5 6
BURSTS ?= 120
TRACES ?=
# kvm: optional "tables.npz ref.npz" of a real model; without it matrices and data are random
RUNS  ?= 40
REAL  ?=

.PHONY: test test-kvc test-kvm lint model synth synth-kvm clean
test: test-kvm test-kvc
test-kvc: $(SEEDS:%=run-%)
test-kvm: $(SEEDS:%=kvmrun-%)
# One seed: a fresh vector set, run at three back-pressure levels. Use make -j test.
run-%: $(BUILD)/tb_kvc
	@python3 tb/gen_vectors.py $(BUILD)/v$*.bin $* $(BURSTS) $(TRACES)
	@set -e; for stall in 0 30 80; do $(BUILD)/tb_kvc $(BUILD)/v$*.bin $* $$stall 200; done
# The same for kvm, with both decoder sizes
kvmrun-%: $(BUILD)/tb_kvm4 $(BUILD)/tb_kvm8
	@python3 tb/gen_kvm.py $(BUILD)/m$*.bin $* $(RUNS) $(REAL)
	@set -e; for g in 4 8; do for stall in 0 30 80; do $(BUILD)/tb_kvm$$g $(BUILD)/m$*.bin $* $$stall 60; done; done

$(BUILD)/tb_kvc: $(RTL) tb/tb_kvc.cpp
	@mkdir -p $(BUILD)/obj
	verilator $(VFLAGS) --cc --exe --build -j 4 -O3 --Mdir $(BUILD)/obj -o ../tb_kvc $(RTL) $(abspath tb/tb_kvc.cpp) > $(BUILD)/build.log 2>&1 || (cat $(BUILD)/build.log; false)
$(BUILD)/tb_kvm%: $(KVM) tb/tb_kvm.cpp
	@mkdir -p $(BUILD)/kvm$*
	verilator $(WARN) --top-module kvm_top -GG=$* -CFLAGS "-DG=$* -O1" --cc --exe --build -j 2 -O3 --Mdir $(BUILD)/kvm$* -o ../tb_kvm$* $(KVM) $(abspath tb/tb_kvm.cpp) > $(BUILD)/kvm$*.log 2>&1 || (cat $(BUILD)/kvm$*.log; false)

lint:
	verilator --lint-only $(VFLAGS) $(RTL)
	verilator --lint-only $(WARN) --top-module kvm_top $(KVM)
model:
	python3 model/kvc_model.py
synth:
	LIB=$(LIB) syn/run.sh
synth-kvm:
	LIB=$(LIB) python3 syn/kvm.py 8
clean:
	rm -rf $(BUILD)
