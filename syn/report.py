"""Roll up syn/run.sh results: area of the whole unit, and the slowest path of each block."""
import pathlib
import re
import sys

out = pathlib.Path(sys.argv[1])
NAND2_UM2 = 3.7536  # sky130_fd_sc_hd__nand2_1
OWN = {}
print(f"{'block':17s} {'own area mm2':>12s} {'path ns':>8s}")
for f in sorted(out.glob("*.stat")):
    m = f.stem
    area = re.findall(r"Chip area for (?:top )?module.*: ([\d.]+)", f.read_text())
    delay = re.findall(r"Delay =\s*([\d.]+) ps", (out / f"{m}.abc").read_text())
    if not area or not delay:
        sys.exit(f"incomplete result for {m}")
    OWN[m] = float(area[-1]) / 1e6
    print(f"{m:17s} {OWN[m]:12.4f} {max(map(float, delay)) / 1000:8.2f}")

# instances under kvc_top; memories are not included
COUNT = {"kvc_bias": 2, "kvc_bfadd": 256, "kvc_encoder": 1, "kvc_decoder": 1, "kvc_wht": 2,
         "kvc_fifo2": 2, "kvc_packer": 1, "kvc_code_reader": 1, "kvc_unpacker": 1}
missing = COUNT.keys() - OWN.keys()
if missing:
    sys.exit(f"no total: missing {', '.join(sorted(missing))}")
total = sum(OWN[m] * n for m, n in COUNT.items())
print(f"\nkvc_top logic, without the two 32 x 2048 bit mean tables: {total:.2f} mm2, "
      f"{total * 1e6 / NAND2_UM2 / 1e6:.2f} M NAND2 equivalents")
