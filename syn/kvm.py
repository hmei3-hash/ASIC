"""Pre-layout area and critical path of kvm_top with yosys/abc.

usage: LIB=cells.lib python3 syn/kvm.py [G]      G: component groups decoded per cycle, 8 or 4

Each entry of PARTS is mapped on its own, with the modules in its `black` list left out, and
counted as often as it occurs. Memories (kvm_ram) are left out everywhere and listed in bits.
"""
import concurrent.futures
import os
import pathlib
import re
import subprocess
import sys

G = int(sys.argv[1]) if len(sys.argv) > 1 else 8
NMAT = 8
LIB = os.environ["LIB"]
NAND2_UM2 = 3.7536  # sky130_fd_sc_hd__nand2_1
OUT = pathlib.Path(f"build/syn_kvm{G}")
RTL = pathlib.Path("rtl")
SOURCES = [RTL / "kvm_pkg.sv"] + sorted(set(RTL.glob("kvm_*.sv")) - {RTL / "kvm_pkg.sv"}) + [RTL / "kvc_fifo2.sv"]
ABC = "+strash;&get,-n;&dch,-f;&nf;&put;buffer,-c;upsize;dnsize;topo;stime,-p;"

# name: (module, parameters, black boxes, instances, side of the unit)
PARTS = {
    "enc_dot": ("kvm_dot", {"K": 128, "AW": 8, "BW": 10}, [], 8, "write"),
    "enc_cordic": ("kvm_cordic", {}, [], 4, "write"),
    "encoder": ("kvm_encoder", {"NMAT": NMAT}, ["kvm_dot", "kvm_cordic"], 1, "write"),
    "packer": ("kvm_packer", {}, [], 1, "write"),
    "fifo_write": ("kvc_fifo2", {"W": 518 + 85}, [], 1, "write"),
    "reader": ("kvm_reader", {"NMAT": NMAT, "G": G}, [], 2, "read"),
    "dec_dot": ("kvm_dot", {"K": 8 * G, "AW": 8, "BW": 12}, [], 128, "read"),
    "dec_cordic": ("kvm_cordic", {}, [], 64, "read"),
    "rotate": ("kvm_rotate", {}, ["kvm_cordic"], 1, "read"),
    "phase": ("kvm_phase", {}, [], 1, "read"),
    "inverse": ("kvm_inverse", {"NMAT": NMAT, "G": G}, ["kvm_dot", "kvm_rotate", "kvm_phase"], 1, "read"),
    "top": ("kvm_top", {"NMAT": NMAT, "G": G}, ["kvm_encoder", "kvm_packer", "kvm_reader", "kvm_inverse", "kvc_fifo2"], 1, "read"),
    "fifo_read": ("kvc_fifo2", {"W": 24 + 65 * G + 4 + (16 // G).bit_length() - 1}, [], 1, "read"),
}


def synth(name):
    module, params, black, _, _ = PARTS[name]
    black = black + ["kvm_ram"]
    files = [f for f in SOURCES if f.stem not in black]
    boxes = [f for f in SOURCES if f.stem in black]
    par = "".join(f"chparam -set {k} {v} {module}; " for k, v in params.items())
    script = (f"read_verilog -sv {' '.join(map(str, files))}; read_verilog -sv -lib {' '.join(map(str, boxes))}; {par}"
              f"hierarchy -check -top {module}; synth -flatten -top {module}; dfflibmap -liberty {LIB}; "
              f"tee -o {OUT}/{name}.abc abc -liberty {LIB} -script {ABC}; "
              f"opt_clean; tee -o {OUT}/{name}.stat stat -liberty {LIB}")
    r = subprocess.run(["yosys", "-q", "-p", script], capture_output=True, text=True)
    if r.returncode:
        return name, None, (r.stdout + r.stderr)[-600:]
    area = re.findall(r"Chip area for (?:top )?module.*: ([\d.]+)", (OUT / f"{name}.stat").read_text())
    delay = re.findall(r"Delay =\s*([\d.]+) ps", (OUT / f"{name}.abc").read_text())
    return name, float(area[-1]) / 1e6, max(map(float, delay)) / 1000


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    todo = os.environ.get("ONLY", " ".join(PARTS)).split()
    total = {"write": 0.0, "read": 0.0}
    print(f"{'part':12s} {'count':>5s} {'mm2 each':>9s} {'mm2':>7s} {'path ns':>8s}", flush=True)
    with concurrent.futures.ThreadPoolExecutor(4) as pool:
        for name, area, delay in pool.map(synth, todo):
            if area is None:
                sys.exit(f"{name} failed: {delay}")
            n, side = PARTS[name][3:]
            total[side] += n * area
            print(f"{name:12s} {n:5d} {area:9.4f} {n * area:7.2f} {delay:8.2f}", flush=True)
    if len(todo) == len(PARTS):
        for side, a in total.items():
            print(f"{side}: {a:.2f} mm2, {a / NAND2_UM2:.2f} M NAND2 equivalents")
        a = sum(total.values())
        print(f"kvm_top logic: {a:.2f} mm2, {a / NAND2_UM2:.2f} M NAND2 equivalents")
    mat = NMAT * 128 * 128 * 8
    small = 2 * NMAT * 4 * 512 + NMAT * 512 + NMAT * 128 * 10 + NMAT * 4 * 512 + 4 * 512 + 16 * 168 + 42 * 192 + 66 * 13
    print(f"memories, not in the area: matrices 2 x {mat / 8 / 1024:.0f} KB, the rest {small / 8 / 1024:.1f} KB")


main()
