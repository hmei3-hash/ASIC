"""Check that the kvm tests notice bugs: build kvm_top with one bug at a time and expect a failure.

usage: python3 tb/mutate_kvm.py [JOBS]      takes about 10 minutes with 4 jobs
"""
import concurrent.futures
import os
import pathlib
import shutil
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
OUT = ROOT / "build" / "mutate"
SEEDS = (1, 2, 3, 4)
# module, text that occurs once, replacement
BUGS = [
    ("kvm_encoder", "12'sd143", "12'sd142"),
    ("kvm_encoder", "at15[69]", "at15[70]"),
    ("kvm_encoder", "-sum[31-:PW]", "sum[31-:PW]"),
    ("kvm_encoder", "!dead98 && eh98 > 0", "!dead98 && eh98 >= 0"),
    ("kvm_inverse", "top_f + EW", "top_e + EW"),
    ("kvm_inverse", "12'sd2047 : (rnd", "12'sd2046 : (rnd"),
    ("kvm_packer", "cnt <= 7'd64;", "cnt < 7'd64;"),
    ("kvm_reader", "cnt >= {1'b0, d_need}", "cnt > {1'b0, d_need}"),
    ("kvm_reader", "cnt_pop <= 8'd65", "cnt_pop <= 8'd64"),
    ("kvm_phase", "use_tok_last ? now + freq", "use_first ? now + freq"),
    ("kvm_top", "prefer <= i_blk ? !sel : sel", "prefer <= !sel"),
    ("kvm_round", "{1'b0, n[W-OW-1]}", "2'b0"),
]


def attempt(k):
    module, old, new = BUGS[k]
    src = OUT / f"src{k}"
    shutil.rmtree(src, ignore_errors=True)
    src.mkdir(parents=True)
    for f in [*(ROOT / "rtl").glob("kvm_*.sv"), ROOT / "rtl/kvc_fifo2.sv"]:
        shutil.copy(f, src)
    text = (src / f"{module}.sv").read_text()
    if text.count(old) != 1:
        return False, f"{module}: '{old}' must occur once; update BUGS"
    (src / f"{module}.sv").write_text(text.replace(old, new))
    files = [src / "kvm_pkg.sv"] + sorted(set(src.glob("*.sv")) - {src / "kvm_pkg.sv"})
    r = subprocess.run(["verilator", "-Wno-fatal", "-Wno-lint", "--cc", "--exe", "--build", "-j", "1", "-O3",
                        "-CFLAGS", "-DG=8 -O0", "--top-module", "kvm_top", "--Mdir", OUT / f"obj{k}", "-o", "tb",
                        *files, ROOT / "tb/tb_kvm.cpp"], capture_output=True, text=True)
    if r.returncode:
        return False, f"{module}: build failed: {r.stderr[-300:]}"
    seen = [s for s in SEEDS if subprocess.run([OUT / f"obj{k}/tb", OUT / f"{s}.bin", "1", "30", "30"],
                                               capture_output=True).returncode]
    return bool(seen), f"{module}: '{old}' -> '{new}': " + (f"caught by seeds {seen}" if seen else "NOT CAUGHT")


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    for s in SEEDS:
        subprocess.run([sys.executable, ROOT / "tb/gen_kvm.py", OUT / f"{s}.bin", str(s), "20"], check=True)
    jobs = int(sys.argv[1]) if len(sys.argv) > 1 else os.cpu_count()
    good = True
    with concurrent.futures.ThreadPoolExecutor(jobs) as pool:
        for ok, note in pool.map(attempt, range(len(BUGS))):
            good &= ok
            print(note, flush=True)
    sys.exit(not good)


main()
