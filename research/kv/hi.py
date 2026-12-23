"""High-ratio KV codecs and a task suite whose answers live in the compressed prefix.
Rate = arithmetic-coding cost under a static Laplace model fitted on calibration text only, plus raw sink tokens."""
import sys, json, time, glob, os, numpy as np
from common import *
name,NP=sys.argv[1],int(sys.argv[2]); P=4096; SINK=4; PAGE=512; RHO=.35; random.seed(0)
m=load(name); L=m.config.num_hidden_layers; D=m.nk*m.hd; J=L*D; f16=lambda t:t.to(torch.float16).float(); T=lambda s:m.tok(s,return_tensors="pt",add_special_tokens=False).input_ids[0]
rd=lambda p:pq.read_table(glob.glob(p,recursive=True)[0]).to_pylist()
code=T("".join(open(f,errors="ignore").read() for f in sorted(glob.glob(os.path.dirname(os.__file__)+"/*.py"))[:40]))
gsm=rd("data/gsm8k/main/train*"); gsmt=rd("data/gsm8k/main/test*"); sq=rd("data/squad/**/validation*"); agtr=rd("data/ag_news/**/train*"); agte=rd("data/ag_news/**/test*")
gs=lambda r:f"Question: {r['question']}\nAnswer: {r['answer']}\n\n"
def cat(kv): return [torch.cat([derot(m,k,0) for k,_ in kv],1),torch.cat([v for _,v in kv],1)]       # [T, layers*D]; keys with position rotation removed
def uncat(X): return [(rerot(m,X[0][:,l*D:(l+1)*D],0),X[1][:,l*D:(l+1)*D]) for l in range(L)]
# ---------- calibration (never overlaps the test prompts)
CAL=[m.ids[i*P:(i+1)*P] for i in range(10)]+[code[i*P:(i+1)*P] for i in range(4)]+[T("".join(gs(r) for r in gsm[2000:2060]))[:P],T("".join(f"Article: {r['text']}\n\n" for r in agtr[90000:90100]))[:P]]
cf=f"results/hical_{name}.pt"
if os.path.exists(cf): MU,WT,U,EV,VAR,VL=torch.load(cf)
else:
    t0=time.time(); X0=kvs(m,CAL[0][:P-1]); ref=None; c0=torch.cat([CAL[0][-1:],m.ids[P:P+256]]); W=torch.zeros(2,L); g=torch.Generator().manual_seed(3)
    r0=score(m,X0,c0,P-1)
    for l in range(L):
        for j in (0,1):
            q=list(X0); t=list(q[l]); mse=.1*t[j][SINK:].var(0).mean(); t[j]=t[j]+torch.randn(t[j].shape,generator=g)*mse.sqrt(); q[l]=tuple(t)
            W[j,l]=(r0.exp()*(r0-score(m,q,c0,P-1))).sum(-1).mean().clamp_min(2e-4)/mse
    WT=[W[j].sqrt().repeat_interleave(D) for j in (0,1)]; print("sens %.0fs"%(time.time()-t0),flush=True)
    S=[torch.zeros(J,J) for _ in "KV"]; s1=[torch.zeros(J) for _ in "KV"]; n=0
    for c in CAL:
        X=cat(kvs(m,c)); n+=len(c)-SINK
        for j in (0,1): y=X[j][SINK:]*WT[j]; S[j].addmm_(y.T,y); s1[j]+=y.sum(0)
    MU=[f16(s/n/w) for s,w in zip(s1,WT)]; U=[];EV=[]
    for j in (0,1):
        mu=s1[j]/n; C=S[j]/n-mu[:,None]*mu[None]; S[j]=None; e,u=torch.linalg.eigh(C); k=min(J,4096); U.append(u[:,-k:].flip(1).half()); EV.append(e.flip(0)); del C,u,e
        print("eigh %.0fs"%(time.time()-t0), "energy in top 256/1024/4096:",[round((EV[j][:a].sum()/EV[j].sum()).item(),3) for a in (256,1024,4096)],flush=True)
    VAR=VL=None
def dct(N): 
    k=torch.arange(N)[:,None]; n=torch.arange(N)[None]; A=torch.cos(math.pi*(n+.5)*k/N)*(2/N)**.5; A[0]/=2**.5; return A
DC=dct(PAGE); BAND=torch.tensor([0 if k==0 else int(math.log2(k))+1 for k in range(PAGE)]); NB=int(BAND.max())+1
UF=[u.float() for u in U]
def fwd(X): return [((X[j][SINK:]-MU[j])*WT[j])@UF[j] for j in (0,1)]           # sensitivity-weighted joint KLT
def pages(Y): 
    n=len(Y); pad=-n%PAGE; Y=torch.cat([Y,Y[-1:].expand(pad,-1)]) if pad else Y; return torch.einsum("kn,bnd->bkd",DC,Y.view(-1,PAGE,Y.shape[1]))
def unpages(Z,n): return torch.einsum("kn,bkd->bnd",DC,Z).flatten(0,1)[:n]
if VAR is None:                                  # mean absolute value -> Laplace scale, per component (and per frequency band)
    a=[0,0]; b=[0,0]; pl=[torch.zeros(L,D,D) for _ in "KV"]
    for c in CAL[::1]:
        X=cat(kvs(m,c)); Y=fwd(X)
        for j in (0,1): a[j]=a[j]+Y[j].abs().mean(0); z=pages(Y[j]).abs().mean(0); b[j]=b[j]+torch.zeros(NB,z.shape[1]).index_add_(0,BAND,z)/torch.bincount(BAND)[:,None]
    VAR=[x/len(CAL) for x in a]; VL=[x/len(CAL) for x in b]; torch.save((MU,WT,U,EV,VAR,VL),cf); print("cal saved",flush=True)
def lap(Y,s,d):                                  # dead-zone quantizer + ideal arithmetic-code length under Laplace(s)
    a=(d/s.clamp_min(1e-9)).clamp(max=60); q=(Y.abs()/d+RHO).floor(); nz=q>0
    bits=torch.where(nz,(1+(q-RHO)*a/math.log(2)-(-torch.expm1(-a)).log2()),-(-torch.expm1(-(1-RHO)*a)).clamp_min(1e-9).log2())
    rec=torch.where(nz,(q-RHO+1/a-1/torch.expm1(a).clamp_min(1e-9))*d,0.)*Y.sign(); return rec,bits.sum()
def codec(Y,mode,d):
    o=[];tot=0.
    for j in (0,1):
        n=len(Y[j]); Z=pages(Y[j]) if mode=="dct" else Y[j]; s=VL[j][BAND] if mode=="dct" else VAR[j]; r,b=lap(Z,s,d); tot+=b.item(); o.append(unpages(r,n) if mode=="dct" else r)
    return o,tot/(2*J*len(Y[0]))
def back(o,X): return [torch.cat([X[j][:SINK],o[j]@UF[j].T/WT[j]+MU[j]]) for j in (0,1)]
# step size for a target rate, chosen on calibration text
Yc=fwd(cat(kvs(m,torch.cat([CAL[3][:P//2],CAL[11][:P//2]])))); STEP={}
def step(mode,ratio):
    lo,hi=-16.,10.; tg=16/ratio-16*SINK/P
    for _ in range(12): t=(lo+hi)/2; r=codec(Yc,mode,2**t)[1]; lo,hi=(t,hi) if r>tg else (lo,t)
    return 2**hi
for mode,rs in (("tok",(10,20,50)),("dct",(20,32,50))):
    for r in rs: STEP[mode,r]=step(mode,r*1.14)
del Yc; print("steps",{k:round(v,4) for k,v in STEP.items()},flush=True)
# ---------- 5x hardware format and 4-bit reference
sys.path.insert(0,"../../model"); import kvc_model as KV
def rtl(X): return [torch.cat([X[j][:SINK],torch.from_numpy(KV.roundtrip((X[j][SINK:]-MU[j]).reshape(-1,128).numpy(),(4,2)[j])).reshape(-1,J)+MU[j]]) for j in (0,1)]
def snap(kv,ids,keep):                           # SnapKV-style: per layer keep tokens the last 256 tokens attend to most
    S=[]; hs=[l.self_attn.register_forward_hook(lambda M,i,o:S.append(o[1][0].float().mean(0).sum(0))) for l in m.model.layers]; old=m.config._attn_implementation; m.set_attn_implementation("eager")
    score(m,[(k[:-256],v[:-256]) for k,v in kv],ids[-256:],len(ids)-256); m.set_attn_implementation(old); [h.remove() for h in hs]; idx=[]
    for s in S: s=s.clone(); s[:SINK]=9e9; s[-64:]=9e9; idx.append(s.topk(int(len(ids)*keep)).indices.sort().values)
    return idx
# ---------- tasks: many independent questions share one prefix through a block mask
def ask(kv,start,segs):                          # segs: (prompt ids, answer ids); questions cannot see each other
    c=DynamicCache(); f=lambda t:t.view(len(t),m.nk,m.hd).transpose(0,1)[None].bfloat16()
    for i,(k,v) in enumerate(kv): c.update(f(k),f(v),i)
    q=torch.cat([torch.cat(s) for s in segs]); pos=torch.cat([torch.arange(start,start+len(a)+len(b)) for a,b in segs]); own=torch.cat([torch.full((len(a)+len(b),),i) for i,(a,b) in enumerate(segs)]); n=len(q); K=len(kv[0][0])
    ok=torch.cat([torch.ones(n,K,dtype=torch.bool),(own[:,None]==own[None])&torch.ones(n,n,dtype=torch.bool).tril()],1); mask=torch.zeros(1,1,n,K+n,dtype=torch.bfloat16).masked_fill(~ok[None,None],torch.finfo(torch.bfloat16).min)
    h=m.model(q[None],past_key_values=c,attention_mask=mask,position_ids=pos[None],use_cache=True).last_hidden_state[0]; o=[];z=0
    for a,b in segs: o.append(m.lm_head(h[z+len(a)-1:z+len(a)+len(b)-1]).float()); z+=len(a)+len(b)
    return o
LAB=["Alpha","Beta","Gamma","Delta"]; LT=[T(" "+x)[0].item() for x in LAB]
def build(i):
    R=random.Random(100+i); out={}
    par=list({r["context"]:0 for r in sq}); by={}
    for r in sq: by.setdefault(r["context"],[]).append(r)
    ctx=[];n=0;ks=[]
    for p in R.sample(par,60):
        r=by[p][0]; t=T(f"{p}\nQuestion: {r['question']}\nAnswer: {r['answers']['text'][0]}\n\n")
        if n+len(t)>P: continue
        ctx.append(t);n+=len(t);ks.append(p)
    qs=[r for p in ks for r in by[p][1:]]; R.shuffle(qs)
    out["squad"]=(torch.cat(ctx),[(T(f"Question: {r['question']}\nAnswer:"),T(" "+r["answers"]["text"][0])) for r in qs[:60]],"em")
    ctx=[];n=0
    for r in R.sample(agtr[:80000],200):
        t=T(f"Article: {r['text']}\nTopic: {LAB[r['label']]}\n\n")
        if n+len(t)>P: break
        ctx.append(t);n+=len(t)
    out["icl"]=(torch.cat(ctx),[(T(f"Article: {r['text']}\nTopic:"),T(" "+LAB[r["label"]])[:1]) for r in R.sample(agte,50)],"cls")
    s=60000+i*7000; names=R.sample("Paris Rome Cairo Lima Oslo Delhi Seoul Quito Tunis Hanoi Dakar Perth Athens Berlin Boston Dublin Havana Jakarta Kyoto London Madrid Miami Moscow Nairobi Prague Sydney Tokyo Vienna Warsaw Zurich".split(),20); cs=[str(R.randint(10000,99999)) for _ in names]; bd=m.ids[s:s+P-450]; st=len(bd)//20
    out["needle"]=(torch.cat([z for k in range(20) for z in (bd[k*st:(k+1)*st],T(f"\nThe access code for {names[k]} is {cs[k]}.\n"))]),[(T(f"\nThe access code for {names[k]} is")if False else T(f"\nThe access code for {names[k]} is {cs[k]}")[:-len(T(cs[k]))],T(cs[k])) for k in range(20)],"em")
    sh=T("".join(gs(r) for r in R.sample(gsm[:1900],40)))[:P]; out["math"]=(sh,[(T(f"\n\nQuestion: {r['question']}\nAnswer:"),T(" "+r["answer"])) for r in R.sample(gsmt,12)],"nll")
    return out
CONF=["BF16","RTL 5.1x"]+[f"{k[0]} {k[1]}x" for k in STEP]+["drop2 only","drop2 + dct 25x"]; STEP["dct",25]=step2=None
Yc=fwd(cat(kvs(m,torch.cat([CAL[3][:P//2],CAL[11][:P//2]])))); STEP["dct",25]=step("dct",28.5); del Yc
res={}; print("ready",flush=True)
for i in range(NP):
    for task,(ctx,segs,kind) in build(i).items():
        t0=time.time(); kv=kvs(m,ctx); X=cat(kv); Y=fwd(X); base=None
        for cn in CONF:
            bits=16.; k2=kv
            if cn.startswith("RTL"): k2=uncat(rtl(X)); bits=3.125+16*SINK/len(ctx)*(1-3.125/16)
            elif "drop2" in cn:
                idx=snap(kv,ctx,.5); src=kv; per=16.
                if "dct" in cn: o,per=codec(Y,"dct",STEP["dct",25]); per+=16*SINK/len(ctx); src=uncat(back(o,X))
                k2=[(k[x],v[x]) for (k,v),x in zip(src,idx)]; bits=per/2
            elif cn!="BF16": mo,r=cn.split(); o,per=codec(Y,mo,STEP[mo,int(r[:-1])]); bits=per+16*SINK/len(ctx); k2=uncat(back(o,X))
            lg=ask(k2,len(ctx),segs); e=res.setdefault(task,{}).setdefault(cn,dict(bits=[],hit=[],nll=[],kl=[]))
            e["bits"].append(bits); lp=[x.log_softmax(-1) for x in lg]; base=lp if base is None else base
            e["nll"]+=[-(a.gather(1,s[1][:,None])).mean().item() for a,s in zip(lp,segs)]; e["kl"]+=[(b.exp()*(b-a)).sum(-1).mean().item() for a,b in zip(lp,base)]
            if kind=="em": e["hit"]+=[int((a.argmax(-1)==s[1]).all()) for a,s in zip(lg,segs)]
            if kind=="cls": e["hit"]+=[int(LT[a[0,LT].argmax()]==s[1][0]) for a,s in zip(lg,segs)]
            if kind=="nll": e["hit"]+=[(a.argmax(-1)==b.argmax(-1)).float().mean().item() for a,b in zip(lp,base)]
        print(i,task,len(ctx),"%.0fs"%(time.time()-t0),flush=True); json.dump(res,open(f"results/hi_{name}.json","w"))
