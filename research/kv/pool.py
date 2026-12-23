import json,numpy as np
rng=np.random.default_rng(0); R="results/"
def load(fs):
    o={}
    for f in fs:
        for t,c in json.load(open(R+f)).items():
            for n,e in c.items():
                if t!="math": o.setdefault((f,t),{})[n]=e
    return o
M={"Qwen":["hi_Qwen2.5-1.5B.json","hi2_Qwen2.5-1.5B.json","hi3_Qwen2.5-1.5B_6.json"],"Llama":["hi3_Llama-3.2-1B.json","hi3_Llama-3.2-1B_6.json"]}
N=["KIVI 4b","spec K4V2","spec K4V4","KLT128/r8@4 fixed","KLT128 fixed","KLT128/r8 fixed","KLT-layer fixed","tok 8x","tok 10x","tok 20x","dct 20x","dct 32x","dct 50x"]
ci=lambda x:(lambda b:f"{100*x.mean():+5.1f} [{100*np.quantile(b,.025):+.1f},{100*np.quantile(b,.975):+.1f}] n={len(x)}")(np.concatenate([x[rng.integers(0,len(x),(500,len(x)))].mean(1) for _ in range(8)]))
P={}
for m,fs in M.items():
    d=load(fs); print("==",m)
    for n in N:
        T={};r=[]
        for (f,t),c in d.items():
            if n in c and len(c[n]["hit"]): T.setdefault(t,[]).append(np.array(c[n]["hit"],float)-np.array(c["BF16"]["hit"])[:len(c[n]["hit"])]); r+=c[n]["bits"]
        if not T: continue
        T={t:np.concatenate(v) for t,v in T.items()}; print(f"{n:18s} {16/np.mean(r):5.1f}x "+" | ".join(f"{t} {ci(x)}" for t,x in T.items())+" | ALL "+ci(np.concatenate(list(T.values()))))
        for t,x in T.items(): P.setdefault(n,{}).setdefault(t,[]).append(x)
print("== both")
for n,T in P.items(): T={t:np.concatenate(v) for t,v in T.items()}; print(f"{n:18s} "+" | ".join(f"{t} {ci(x)}" for t,x in T.items())+" | ALL "+ci(np.concatenate(list(T.values()))))
