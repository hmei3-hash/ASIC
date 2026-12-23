"""Energy per block of a mapped netlist, from the switching of every net under real data.

    power.py NET_JSON CELLS_LIB STIMULUS_JSON STA_BINARY [PERIOD_NS]

The netlist is evaluated cycle by cycle in topological order, so each net changes at most once
per cycle: glitches are not counted, and there are no wires yet. OpenSTA turns the activity
into power. Stimulus: {"const": {port: int}, "cycles": [{port: int}, ...], "skip": n}.
"""
import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path


def body(text, start):
    depth, i = 1, start
    while depth:
        depth += {"{": 1, "}": -1}.get(text[i], 0)
        i += 1
    return text[start:i - 1]


def read_cells(lib):
    text, cells = Path(lib).read_text(), {}
    for m in re.finditer(r'\n\s*cell \("?(\w+)"?\) \{', text):
        b = body(text, m.end())
        pins = {}
        for p in re.finditer(r'\n\s*pin \("?(\w+)"?\) \{', b):
            pb = body(b, p.end())
            f = re.search(r'\bfunction\s*:\s*"([^"]*)"', pb)
            if re.search(r'direction\s*:\s*"?output', pb):
                pins[p.group(1)] = f.group(1) if f else None
        ff = re.search(r'\bff \("?(\w+)"?\s*,\s*"?(\w+)"?\)\s*\{(.*?)\}', b, re.S)
        cells[m.group(1)] = pins, ff and (ff.group(1), dict(re.findall(r'(\w+)\s*:\s*"([^"]*)"', ff.group(3))))
    return cells


def expression(func, conn):
    """Liberty function as a C expression on net values."""
    func = re.sub(r"\b([A-Za-z]\w*)\b", lambda m: conn[m.group(1)], func)
    func = re.sub(r"(\S+)'", r"!\1", func)
    return func.replace("*", "&").replace("+", "|")


def nets(m):
    return sorted({b for x in m["cells"].values() for v in x["connections"].values() for b in v if isinstance(b, int)})


def verilog(top, m, cells):
    """Flat netlist: nets are n<bit>, cells u<index>."""
    inputs = [b for p in m["ports"].values() if p["direction"] == "input" for b in p["bits"]]
    known = set(inputs)
    v = [f"module {top}({','.join(f'n{b}' for b in inputs)});"]
    v += [f"input n{b};" for b in inputs]
    v += [f"wire n{b};" for b in nets(m) if b not in known]
    for i, x in enumerate(m["cells"].values()):
        con = ",".join(f".{k}({f'n{b[0]}' if isinstance(b[0], int) else chr(49) + chr(39) + 'b' + ('1' if b[0] == '1' else '0')})"
                       for k, b in x["connections"].items() if b)
        v.append(f"{x['type']} u{i}({con});")
    return "\n".join(v) + "\nendmodule\n"


def main(net, lib, stim_file, sta, period=1.0):
    module = json.loads(Path(net).read_text())["modules"]
    (top, m), = [(k, v) for k, v in module.items() if v["cells"]]
    cells, stim = read_cells(lib), json.loads(Path(stim_file).read_text())
    ref = lambda b: f"n[{b}]" if isinstance(b, int) else ("1" if b == "1" else "0")
    clock = m["ports"]["clk"]["bits"][0]
    inputs = [b for p in m["ports"].values() if p["direction"] == "input" for b in p["bits"]]
    count = 1 + max(b for c in m["cells"].values() for x in c["connections"].values() for b in x if isinstance(b, int))
    count = max(count, 1 + max(b for p in m["ports"].values() for b in p["bits"] if isinstance(b, int)))

    comb, flops, driver, reads = {}, [], {}, {}
    for name, c in m["cells"].items():
        outs, ff = cells[c["type"]]
        conn = {k: ref(v[0]) for k, v in c["connections"].items()}
        for pin, func in outs.items():
            bits = c["connections"].get(pin)
            if not bits or not isinstance(bits[0], int):
                continue
            if ff:
                inv = pin == "QN"
                flops.append((bits[0], inv, expression(ff[1]["next_state"], conn), conn, ff[1]))
            else:
                comb[bits[0]] = expression(func, conn)
                reads[bits[0]] = [v[0] for k, v in c["connections"].items() if k not in outs and isinstance(v[0], int)]
    order, state = [], {}
    for root in comb:
        stack = [(root, iter(reads[root]))]
        if state.get(root):
            continue
        state[root] = 1
        while stack:
            node, it = stack[-1]
            nxt = next((r for r in it if r in comb and not state.get(r)), None)
            if nxt is None:
                order.append(node)
                stack.pop()
            else:
                state[nxt] = 1
                stack.append((nxt, iter(reads[nxt])))

    cyc = stim["cycles"]
    rows = [[(v >> i) & 1 for p, d in m["ports"].items() if d["direction"] == "input" and p != "clk"
             for v in [{**stim["const"], **c}.get(p, 0)] for i in range(len(d["bits"]))] for c in cyc]
    pins = [b for p, d in m["ports"].items() if d["direction"] == "input" and p != "clk" for b in d["bits"]]
    chunks = [order[i:i + 2000] for i in range(0, len(order), 2000)]
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        c = [f"#include <stdio.h>\nstatic unsigned char n[{count}],p[{count}],q[{len(flops)}];"
             f"static const int pin[]={{{','.join(map(str, pins))}}};"]
        for i, ch in enumerate(chunks):
            c.append(f"static void f{i}(void){{" + "".join(f"n[{b}]=({comb[b]})&1;" for b in ch) + "}")
        fl = [flops[i:i + 2000] for i in range(0, len(flops), 2000)]
        k = 0
        for i, ch in enumerate(fl):
            c.append(f"static void d{i}(void){{")
            for b, inv, expr, conn, ff in ch:
                e = f"({expr})&1"
                if "clear" in ff:
                    e = f"({expression(ff['clear'], conn)})&1?0:{e}"
                if "preset" in ff:
                    e = f"({expression(ff['preset'], conn)})&1?1:{e}"
                c.append(f"q[{k}]=({e})^{int(inv)};")
                k += 1
            c.append("}")
        c.append(f"static const int fo[]={{{','.join(str(f[0]) for f in flops)}}};")
        c.append("int main(void){int ch;for(int t=0;;t++){"
                 "for(unsigned i=0;i<sizeof pin/sizeof*pin;i++){ch=getchar();if(ch==EOF)return 0;n[pin[i]]=ch-'0';}"
                 + "".join(f"f{i}();" for i in range(len(chunks)))
                 + f'for(int i=0;i<{count};i++)if(t==0||n[i]!=p[i]){{printf("%d %d %d\\n",t,i,n[i]);p[i]=n[i];}}'
                 + "".join(f"d{i}();" for i in range(len(fl)))
                 + f"for(int i=0;i<{len(flops)};i++)n[fo[i]]=q[i];}}}}")
        (tmp / "s.c").write_text("\n".join(c))
        subprocess.run(["cc", "-O1", "-w", "-o", tmp / "s", tmp / "s.c"], check=True)
        text = "".join("".join(map(str, r)) for r in rows)
        out = subprocess.run([tmp / "s"], input=text, capture_output=True, text=True, check=True).stdout

        used = nets(m)
        (tmp / "net.v").write_text(verilog(top, m, cells))
        # OpenSTA matches ports and instance pins by hierarchical name.
        half, vcd = int(period * 500), ["$timescale 1ps $end", "$scope module top $end"]
        vcd += [f"$var wire 1 s{b} n{b} $end" for b in inputs]
        for i, x in enumerate(m["cells"].values()):
            for k, b in x["connections"].items():
                if k in cells[x["type"]][0] and b and isinstance(b[0], int):
                    vcd += [f"$scope module u{i} $end", f"$var wire 1 s{b[0]} {k} $end", "$upscope $end"]
        vcd += ["$upscope $end", "$enddefinitions $end"]
        changes, use = {}, set(used)
        for line in out.splitlines():
            t, b, val = map(int, line.split())
            if t >= stim["skip"] and b in use and b != clock:
                changes.setdefault(t, []).append((b, val))
        total = len(cyc) - stim["skip"]
        # Start from the values reached during the skipped cycles.
        start = {}
        for line in out.splitlines():
            t, b, val = map(int, line.split())
            if t < stim["skip"]:
                start[b] = val
        vcd += ["#0"] + [f"{start.get(b, 0)}s{b}" for b in used if b != clock] + [f"0s{clock}"]
        for i in range(total):
            vcd += [f"#{(2 * i + 1) * half}", f"1s{clock}"] + [f"{x}s{b}" for b, x in changes.get(i + stim["skip"], [])]
            vcd += [f"#{(2 * i + 2) * half}", f"0s{clock}"]
        (tmp / "a.vcd").write_text("\n".join(vcd) + "\n")
        (tmp / "p.tcl").write_text(f"""read_liberty {lib}
read_verilog {tmp}/net.v
link_design {top}
create_clock -name clk -period {period} [get_ports n{clock}]
read_power_activities -scope top -vcd {tmp}/a.vcd
report_power -digits 5
exit
""")
        rep = subprocess.run([sta, "-no_splash", "-exit", tmp / "p.tcl"], capture_output=True, text=True)
        print(rep.stdout[-1200:], rep.stderr[-500:])


if __name__ == "__main__":
    main(*sys.argv[1:5], *map(float, sys.argv[5:6]))
