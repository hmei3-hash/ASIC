"""Pair a quality.py result with nd_<model>_6.json. Usage: python qshow.py <codec name>"""
import json,sys,numpy as np
rng=np.random.default_rng(0); cd=sys.argv[1]; R="results/"
ci=lambda x:(lambda b:f"{100*x.mean():+.1f} [{100*np.quantile(b,.025):+.1f},{100*np.quantile(b,.975):+.1f}] n={len(x)}")(x[rng.integers(0,len(x),(4000,len(x)))].mean(1))
A={}
for m in ("Qwen2.5-1.5B","Llama-3.2-1B"):
    q=json.load(open(f"results/q_{m}_{cd}_6.json")); o=json.load(open(f"{R}nd_{m}_6.json"))
    q={t:{("BF16" if c=="BF16" else cd):v for c,v in d.items()} for t,d in q.items()}
    for t in q:
        h=lambda d,c:np.array(d[t][c]["hit"],float); n=len(h(q,cd)); new=h(q,cd)
        print(m,t,"BF16 rerun agrees with stored run:",f"{(h(q,'BF16')==h(o,'BF16')[:n]).mean():.3f}","acc BF16 %.3f per-component %.3f new %.3f"%(h(q,"BF16").mean(),h(o,"KLT128/r8@4 fixed")[:n].mean(),new.mean()))
        for k,v in (("vs BF16",new-h(q,"BF16")),("vs per-component",new-h(o,"KLT128/r8@4 fixed")[:n]),("vs float g8",new-h(json.load(open(f"{R}q_{m}_g8_6.json")),"g8")[:n]),("vs KIVI 4b",new-h(o,"KIVI 4b")[:n])):
            for mm in (m,"both"):
                for tt in (t,"ALL"): A.setdefault((mm,k,tt),[]).append(v)
for k in sorted(A): print(*k,ci(np.concatenate(A[k])))
