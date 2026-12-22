RTL   := rtl/kvc_pkg.sv $(filter-out rtl/kvc_pkg.sv,$(wildcard rtl/*.sv))
VFLAGS := -Wall -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-PINCONNECTEMPTY -Wno-UNOPTFLAT --top-module kvc_top_fixed
BUILD := build
SEEDS ?= 1 2 3 4 5 6
BURSTS ?= 120
TRACES ?=

.PHONY: test lint model synth clean
test: $(SEEDS:%=run-%)
# One seed: a fresh vector set, run at three back-pressure levels. Use make -j test.
run-%: $(BUILD)/tb_kvc
	@python3 tb/gen_vectors.py $(BUILD)/v$*.bin $* $(BURSTS) $(TRACES)
	@set -e; for stall in 0 30 80; do $(BUILD)/tb_kvc $(BUILD)/v$*.bin $* $$stall 200; done

$(BUILD)/tb_kvc: $(RTL) tb/tb_kvc.cpp
	@mkdir -p $(BUILD)/obj
	verilator $(VFLAGS) --cc --exe --build -j 4 -O3 --Mdir $(BUILD)/obj -o ../tb_kvc $(RTL) $(abspath tb/tb_kvc.cpp) > $(BUILD)/build.log 2>&1 || (cat $(BUILD)/build.log; false)

lint:
	verilator --lint-only $(VFLAGS) $(RTL)
model:
	python3 model/kvc_model.py
synth:
	LIB=$(LIB) syn/run.sh
clean:
	rm -rf $(BUILD)
