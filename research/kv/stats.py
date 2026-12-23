"""How much redundancy is there? Lossless bounds, prediction gains (token/layer delta), and spectrum."""
import sys, torch, common as C
from common import *
m=load(sys.argv[1]); X=[kvs(m,m.ids[s:s+4096]) for s in (0,4096)]; L=len(X[0])
def H(c,dim=0): p=c/c.sum(dim,True).clamp_min(1); return -(p*p.clamp_min(1e-12).log2()).sum(dim)
def expo(t): return ((t.bfloat16().view(torch.int16).int()>>7)&255)
tot=dict(global_=0,chan=0,mant=0); g=dict(tok=[],tokopt=[],layer=[],klt=[],klt_dct=[]); ex=[]
for l in range(L):
    for j,nm in enumerate("KV"):
        raw=X[0][l][j]; x=derot(m,raw,0) if j==0 else raw
        e=expo(raw); D=e.shape[1]
        tot["global_"]+=H(torch.bincount(e.flatten(),minlength=256).float())
        h=torch.zeros(256,D); h.scatter_add_(0,e.long(),torch.ones_like(e,dtype=torch.float)); tot["chan"]+=H(h).mean()
        man=(raw.bfloat16().view(torch.int16).int()&127); tot["mant"]+=H(torch.bincount(man.flatten(),minlength=128).float())
        y=(x-x[4:].mean(0))[4:]; v=y.var(0)
        d=y[1:]-y[:-1]; g["tok"].append((d.var(0).log2()-v.log2()).mean()/2)
        r=(y[1:]*y[:-1]).mean(0)/v; g["tokopt"].append((1-r**2).clamp_min(1e-4).log2().mean()/2)
        if l:
            p=X[0][l-1][j]; p=derot(m,p,0) if j==0 else p; p=(p-p[4:].mean(0))[4:]
            A=torch.linalg.solve(p.T@p+1e-3*torch.eye(D)*p.pow(2).sum()/D, p.T@y)            # best linear predictor from the layer below
            q=X[1][l-1][j]; q=derot(m,q,0) if j==0 else q; z=X[1][l][j]; z=derot(m,z,0) if j==0 else z
            mp,mz=X[0][l-1][j],x; mp=derot(m,mp,0) if j==0 else mp
            res=(z-x[4:].mean(0))[4:]-((q-mp[4:].mean(0))[4:]@A); zz=(z-x[4:].mean(0))[4:]
            g["layer"].append((res.var(0).log2()-zz.var(0).log2()).mean()/2)
        S,U=torch.linalg.eigh(torch.cov(y.T)); t=X[1][l][j]; t=derot(m,t,0) if j==0 else t
        c=((t-x[4:].mean(0))[4:])@U; vt=c.var(0).clamp_min(1e-9); g["klt"].append((vt.log2().mean()-(t[4:].var(0)).log2().mean())/2)
        ev=vt.sort(descending=True).values.cumsum(0)/vt.sum(); ex.append([ev[int(D*f)-1].item() for f in (.1,.2,.33,.5)])
        N=16; cc=c[:len(c)//N*N].reshape(-1,N,D); T=torch.tensor([[ (1/N if k==0 else 2/N)**.5*math.cos(math.pi*(n+.5)*k/N) for n in range(N)] for k in range(N)])
        cd=torch.einsum("kn,bnd->bkd",T,cc); g["klt_dct"].append((cd.pow(2).mean(0).clamp_min(1e-9).log2().mean()-cc.reshape(-1,D).pow(2).mean(0).clamp_min(1e-9).log2().mean())/2)
n=2*L; print(sys.argv[1]); print("BF16 bits: exponent entropy global %.2f, per-channel %.2f; mantissa entropy %.2f of 7; sign 1"%(tot["global_"]/n,tot["chan"]/n,tot["mant"]/n))
print("lossless bound, per-channel exponent model: %.2fx"%(16/(1+(tot["mant"]+tot["chan"])/n)))
for k,v in g.items(): print(f"{k:8s} bits/element saved vs per-channel coding: {-sum(v)/len(v):+.2f}  (K {-(sum(v[0::2])/len(v[0::2]) if k!='layer' else sum(v[0::2])/len(v[0::2])):+.2f})")
print("energy kept by top 10/20/33/50% shared directions (held-out): ",[round(sum(e[i] for e in ex)/len(ex),3) for i in range(4)])
