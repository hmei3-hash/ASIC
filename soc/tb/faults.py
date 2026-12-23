"""Check the tests themselves: break the RTL in one place at a time and see whether a test notices.

    python3 soc/tb/faults.py vsum|tile [NUMBER ...]

Run run_vsum.sh or run_tile.sh first: their vector files in /tmp/vsum_tb and /tmp/tile_tb are reused.
Every fault needs its own build, so all of `tile` takes about half an hour on four cores.
"""
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

TB = Path(__file__).resolve().parent
SOC, ROOT = TB.parent, TB.parent.parent
CODEC = [ROOT / "rtl/kvm_pkg.sv", *sorted(set(ROOT.glob("rtl/kvm_*.sv")) - {ROOT / "rtl/kvm_pkg.sv"}),
         ROOT / "rtl/kvc_fifo2.sv", SOC / "rtl/kva_vsum.sv"]

VSUM = [  # text, replacement
    ("vld[2] && live3[j]", "vld[2]"),
    ("+ UW'(shifted[0])", ""),
    ("half3 == 1'(h)", "half1 == 1'(h)"),
    ("acc[half3]", "acc[0]"),
    ("half3 <= half2", "half3 <= half1"),
    ("ediff > 8'd31 ? 5'd31 : ", ""),
    (" + AW'(neg3[j])", ""),
    ("{hi, 4'b0}", "{hi, 3'b0}"),
    ("&& in_header != '0", ""),
    ("|vld;", "|vld[1:0];"),
    ("sum[OW:OW-1] == 2'b01", "1'b0"),
    ("(OW+1)'(moved[0])", "(OW+1)'(0)"),
    ("length = SW'(i + 1)", "length = SW'(i)"),
    ("+ (SW+1)'(headroom)", ""),
    ("excess < 0 ? '0 : ", ""),
    ("9 - UW", "8 - UW"),
    ("row[rd_row]", "row[0]"),
    ("{AW{neg3[j]}}", "{1'b0,{(AW-1){neg3[j]}}}"),
    ("assign step = state == SEND && (!out_valid || out_ready)", "assign step = state == SEND"),
    ("^ {AW{held[AW*j+AW-1]}}", "^ {AW{1'b0}}"),
]
TILE = [  # decoder size, text, replacement
    (8, "o_exp - EW'({1'b0, s_wexp})", "o_exp"),
    (8, "headroom[s_mat*3+:3]", "3'd0"),
    (8, ".ac_last(row == 2'd3)", ".ac_last(row == 2'd2)"),
    (8, "assign v_half   = cq_beat[0];", "assign v_half   = 1'b0;"),
    (8, "assign v_live[i] = cq_mask[i/8];", "assign v_live[i] = 1'b1;"),
    (8, "assign aw_ready = take && cq_blk_last;", "assign aw_ready = take;"),
    (8, "if (take && cq_blk_last && cq_run_last) state <= READ;", "if (take && cq_run_last) state <= READ;"),
    (8, ".rd_valid(state == READ && !v_valid && !busy)", ".rd_valid(state == READ)"),
    (8, ".clear(state == CLEAR)", ".clear(state == CLEAR && row == 2'd1)"),
    (4, "if (!cq_beat[0]) v_live[32+:32] <= '0;", ""),
    (4, "take && (cq_beat[0] || cq_blk_last)", "take && cq_beat[0]"),
    (4, "assign o_ready = ac_ready && ac_beat[0];", "assign o_ready = ac_ready;"),
    (4, "!v_valid && ", ""),
    (4, "v_half   <= cq_beat[1];", "v_half   <= cq_beat[0];"),
]


def caught(unit, number):
    fault = (VSUM if unit == "vsum" else TILE)[number]
    text, new = fault[-2:]
    top = "kva_vsum" if unit == "vsum" else "kvt_top"
    source = (SOC / f"rtl/{top}.sv").read_text()
    assert text in source, f"fault {number} no longer matches the RTL"
    with tempfile.TemporaryDirectory() as tmp:
        broken = Path(tmp) / f"{top}.sv"
        broken.write_text(source.replace(text, new))
        extra = [] if unit == "vsum" else [f"-GG={fault[0]}", *CODEC]
        subprocess.run(["verilator", "--cc", "--exe", "--build", "-j", "1", "-O3", "-Wno-fatal", "-Wno-lint", "--assert",
                        "--x-initial", "unique", "-CFLAGS", "-O0", "--Mdir", f"{tmp}/obj", "--top", top, *extra,
                        broken, TB / f"tb_{unit}.cpp", "-o", "t"], check=True, capture_output=True)
        if unit == "vsum":
            tests = [[f"/tmp/vsum_tb/v{seed}.txt", stall] for seed, stall in ((2, "30"), (1, "0"))]
        else:
            tests = [[f"/tmp/tile_tb/v{seed}.bin", "1", "30", "128", "1"] for seed in range(1, 7)]
        for args in tests:
            try:
                if subprocess.run([f"{tmp}/obj/t", *args], capture_output=True, timeout=300).returncode:
                    return True
            except subprocess.TimeoutExpired:
                return True
    return False


def main(unit, *numbers):
    faults = VSUM if unit == "vsum" else TILE
    numbers = [int(n) for n in numbers] or range(len(faults))
    missed = 0
    with ThreadPoolExecutor(4 if unit == "vsum" else 3) as pool:
        for n, ok in zip(numbers, pool.map(lambda n: caught(unit, n), numbers)):
            missed += not ok
            print(f"{unit} {n}: {'caught' if ok else 'MISSED'}  {faults[n][-2]}", flush=True)
    return missed


if __name__ == "__main__":
    sys.exit(bool(main(*sys.argv[1:])))
