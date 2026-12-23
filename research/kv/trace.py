import sys,os,json,numpy as np; from common import *
O="traces/"; os.makedirs(O,exist_ok=True); meta=[]
for n in ("Qwen2.5-1.5B","SmolLM2-1.7B"):
    m=load(n); D=m.nk*m.hd; cal=kvs(m,m.ids[:4096]); kv=kvs(m,m.ids[8192:8192+1024]); L=len(kv)
    for l in (0,L//2,L-1):
        for j,k in enumerate("KV"):
            f=f"{n}_L{l}_{k}"; kv[l][j].bfloat16().view(torch.int16).numpy().astype("<u2").tofile(O+f+".bf16"); mu=cal[l][j][4:].mean(0).bfloat16(); mu.view(torch.int16).numpy().astype("<u2").tofile(O+f+".mean.bf16")
            x=kv[l][j][4:]; meta.append(dict(file=f+".bf16",mean_file=f+".mean.bf16",shape=[1024,D],heads=m.nk,head_dim=m.hd,max_abs_mean_over_std=round((mu.float().abs()/x.std(0)).max().item(),1),energy_in_mean=round((mu.float().pow(2).sum()/x.pow(2).sum(1).mean()).item(),3)))
json.dump(meta,open(O+"meta.json","w"),indent=1); print(json.dumps(meta)[:3000])
