import json,sys,numpy as np
rng=np.random.default_rng(0)
for f in sys.argv[1:]:
    d=json.load(open(f)); print("\n"+f)
    for cn in d["squad"]:
        s=f"{cn:16s}"
        for t in ("squad","icl","needle","math"):
            if cn not in d.get(t,{}): continue
            e,b=d[t][cn],d[t]["BF16"]; h=np.array(e["hit"],float); x=h-np.array(b["hit"][:len(h)],float); bs=x[rng.integers(0,len(x),(4000,len(x)))].mean(1)
            s+=f"| {t} {16/np.mean(e['bits']):5.1f}x {100*h.mean():5.1f} ({100*x.mean():+5.1f} [{100*np.quantile(bs,.025):+.1f},{100*np.quantile(bs,.975):+.1f}]) dNLL {np.mean(e['nll'])-np.mean(b['nll']):+.3f} "
        print(s)
    print({t:len(d[t]["BF16"]["hit"]) for t in d})
