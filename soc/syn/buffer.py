"""Add buffer trees to the high-fanout nets of a mapped netlist, then report its area and delay.

    buffer.py NET_JSON CELLS_LIB [STA_BINARY]

ABC leaves nets driven by flip-flops and inputs unbuffered and times them as ideal, which hides
their delay and makes the slow edges behind them look like switching energy. NET_JSON is rewritten.
"""
import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

from power import body, read_cells, verilog

FANOUT = 16
BUFFER = "BUF_X4"              # pins A and Z


def add_buffers(m, cells):
    clock = m["ports"]["clk"]["bits"][0]
    fresh = 1 + max(b for x in [*m["cells"].values()] for v in x["connections"].values() for b in v if isinstance(b, int))
    fresh = max(fresh, 1 + max(b for p in m["ports"].values() for b in p["bits"] if isinstance(b, int)))
    sinks = {}
    for name, x in m["cells"].items():
        for pin, b in x["connections"].items():
            if b and isinstance(b[0], int) and b[0] != clock and pin not in cells[x["type"]][0]:
                sinks.setdefault(b[0], []).append((x, pin))
    count = 0
    for net, pins in sinks.items():
        while len(pins) > FANOUT:
            level = []
            for i in range(0, len(pins), FANOUT):
                for x, pin in pins[i:i + FANOUT]:
                    x["connections"][pin] = [fresh]
                new = {"type": BUFFER, "connections": {"A": [net], "Z": [fresh]}}
                m["cells"][f"fanout_{count}"] = new
                level.append((new, "A"))
                count, fresh = count + 1, fresh + 1
            pins = level
    return count


def main(net, lib, sta=None):
    data, text = json.loads(Path(net).read_text()), Path(lib).read_text()
    (top, m), = [(k, v) for k, v in data["modules"].items() if v["cells"]]
    cells = read_cells(lib)
    count = add_buffers(m, cells)
    Path(net).write_text(json.dumps({"modules": {top: m}}))
    area = {x.group(1): float(re.search(r"\barea\s*:\s*([\d.]+)", body(text, x.end())).group(1))
            for x in re.finditer(r'\n\s*cell \("?(\w+)"?\) \{', text)}
    line = f"{sum(area[x['type']] for x in m['cells'].values()):.0f} um2, {count} buffers added"
    if sta:
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            (tmp / "net.v").write_text(verilog(top, m, cells))
            clock = m["ports"]["clk"]["bits"][0]
            resets = " ".join(f"n{b}" for b in m["ports"].get("rst_n", {"bits": []})["bits"])
            data_in = " ".join(f"n{b}" for p, d in m["ports"].items() if d["direction"] == "input" and p != "clk"
                               for b in d["bits"])
            (tmp / "t.tcl").write_text(f"""read_liberty {lib}
read_verilog {tmp}/net.v
link_design {top}
create_clock -name clk -period 10 [get_ports n{clock}]
set_input_delay 0 -clock clk [get_ports {{{data_in}}}]
{f'set_false_path -from [get_ports {{{resets}}}]' if resets else ''}
report_checks -path_delay max
exit
""")
            rep = subprocess.run([sta, "-no_splash", "-exit", tmp / "t.tcl"], capture_output=True, text=True).stdout
            slack = re.search(r"^\s*(-?[\d.]+)\s+slack", rep, re.M)
            line += f", {10 - float(slack.group(1)):.2f} ns" if slack else ", no timing: " + rep[-400:]
    print(line)


if __name__ == "__main__":
    main(*sys.argv[1:4])
