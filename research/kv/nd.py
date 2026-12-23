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
for mode,rs in (("tok",(8,10,20,50)),("dct",(20,32,50))):
    for r in rs: STEP[mode,r]=step(mode,r*1.14)
del Yc; print("steps",{k:round(v,4) for k,v in STEP.items()},flush=True)
# ---------- per-layer (small matrix) variants, built from four calibration prefixes
CS=[torch.zeros(L,D,D) for _ in "KV"]; Xs=[cat(kvs(m,CAL[c])) for c in (1,4,11,14)]
def lay(X): return [((X[j][SINK:]-MU[j])*WT[j]).view(-1,L,D).transpose(0,1) for j in (0,1)]
for X in Xs:
    for j,y in enumerate(lay(X)): CS[j]+=y.transpose(1,2)@y/len(Xs)/y.shape[1]
UL=[];SL=[];UB=[];SB=[];U64=[];S64=[]
def blk(C,n):
    e,u=torch.linalg.eigh(torch.stack([torch.stack([C[l][a:a+n,a:a+n] for a in range(0,D,n)]) for l in range(L)])); return torch.stack([torch.block_diag(*u[l]) for l in range(L)]),e.flatten(1).clamp_min(1e-9)
for j in (0,1):
    e,u=torch.linalg.eigh(CS[j]); UL.append(u.flip(2)); SL.append(e.flip(1).clamp_min(1e-9))
    u,e=blk(CS[j],128); UB.append(u); SB.append(e); u,e=blk(CS[j],64); U64.append(u); S64.append(e)
def qc(U,b): c=U.abs().amax((1,2),True)/(2**(b-1)-1); return (U/c).round()*c          # b-bit matrix coefficients
UQ={b:[qc(u,b) for u in UB] for b in (4,6)}
AB=[torch.stack([(y@UL[j]).abs().mean(1) for y in [lay(X)[j] for X in Xs]]).mean(0) for j in (0,1)]
def G(b): x=torch.randn(100000,generator=torch.Generator().manual_seed(2)); return min((float(((((x/s).floor().clamp(-2**(b-1),2**(b-1)-1)+.5)*s-x)**2).mean()),float(s)) for s in torch.logspace(-2,.4,200))[1]
ST8=torch.tensor([1.]+[G(b) for b in range(1,9)])
def alloc(S,tg):
    v=torch.stack(S); lo,hi=-60.,60.
    for _ in range(60): t=(lo+hi)/2; b=(.5*v.log2()-t).round().clamp(0,8); lo,hi=(t,hi) if b.mean()>tg else (lo,t)
    return b.long()
def fixed(X,U,S,BB,tg,M=None):
    M=M or MU; o=[];bt=0.
    for j in (0,1):
        y=((X[j][SINK:]-M[j])*WT[j]).view(-1,L,D).transpose(0,1)
        b=BB[j][:,None]; on=b>0; sd=S[j].sqrt()[:,None]; z=(y@U[j])/sd; zb=(z*on).view(L,-1,D//128,128); g=f16((zb.pow(2).sum(3,True)/on.view(L,1,D//128,128).sum(3,True).clamp_min(1)).sqrt()).clamp_min(1e-6).expand_as(zb).reshape(z.shape)
        st=ST8[b]; h=2.**(b-1); q=torch.where(on,((z/g/st).floor().clamp(-h,h-1)+.5)*st*g,0.)*sd
        o.append(torch.cat([X[j][:SINK],(q@U[j].transpose(1,2)).transpose(0,1).flatten(1)/WT[j]+M[j]])); bt+=b.float().mean().item()/2
    return o,bt+16/128
BLF,BBF,B64=alloc(SL,3.0),alloc(SB,3.0),alloc(S64,3.0)
def layec(X,d):
    o=[];bt=0.
    for j,y in enumerate(lay(X)): r,b=lap(y@UL[j],AB[j][:,None],d); bt+=b.item(); o.append(torch.cat([X[j][:SINK],(r@UL[j].transpose(1,2)).transpose(0,1).flatten(1)/WT[j]+MU[j]]))
    return o,bt/(2*J*(len(X[0])-SINK))
Xc=[torch.cat([Xs[0][j][:P//2],Xs[2][j][:P//2]]) for j in (0,1)]
def lstep(r):
    lo,hi=-16.,10.
    for _ in range(12): t=(lo+hi)/2; b=layec(Xc,2**t)[1]; lo,hi=(t,hi) if b>16/(r*1.12)-16*SINK/P else (lo,t)
    return 2**hi
LS={r:lstep(r) for r in (10,16)}; MR=[]                      # MR: means of keys/values as stored (rotation left in), for the RTL format
for j in (0,1): MR.append(f16(torch.stack([(rerot_all(X[0]) if j==0 else X[1])[SINK:].mean(0) for X in Xs]).mean(0)) if False else None)
rot=lambda X:torch.cat([rerot(m,X[0][:,l*D:(l+1)*D],0) for l in range(L)],1)
MRK=f16(torch.stack([torch.cat([rerot(m,X[0][:,l*D:(l+1)*D],0) for l in range(L)],1)[SINK:].mean(0) for X in Xs]).mean(0))
def blk8(U): c=U.abs().amax(1,True)/127; return (U/c.clamp_min(1e-9)).round()*c                 # 8-bit coefficients, one scale per component (column of U)
UQ[8]=[blk8(u) for u in UB]
CN=sum((lambda y:y.transpose(1,2)@y/y.shape[1]/len(Xs))(((rot(X)[SINK:]-MRK)*WT[0]).view(-1,L,D).transpose(0,1)) for X in Xs); un,en=blk(CN,128)
UN=[un,UB[1]]; SN=[en,SB[1]]; BN=alloc(SN,3.0); UN8=[blk8(u) for u in UN]; BN4=alloc(SN,3.8); BB4=alloc(SB,3.8)
print("nonzero components per layer, K then V:",[(b>0).sum(1).tolist() for b in BBF],"of",D,"| max bits",int(BBF.max()),flush=True); print("per 128-block payload bits min/max:",[(b.view(L,-1,128).sum(2).min().item(),b.view(L,-1,128).sum(2).max().item()) for b in BBF],flush=True)
del Xs,Xc
# ---------- 5x hardware format and 4-bit reference
sys.path.insert(0,"../../model"); import kvc_model as KV
def rtl(X): return [torch.cat([X[j][:SINK],torch.from_numpy(KV.roundtrip((X[j][SINK:]-MU[j]).reshape(-1,128).numpy(),(4,2)[j])).reshape(-1,J)+MU[j]]) for j in (0,1)]
def snap(kv,ids,keep):                           # SnapKV-style: per layer keep tokens the last 256 tokens attend to most
    S=[]; hs=[l.self_attn.register_forward_hook(lambda M,i,o:S.append(o[1][0].float().mean(0).sum(0))) for l in m.model.layers]; old=m.config._attn_implementation; m.set_attn_implementation("eager")
    score(m,[(k[:-256],v[:-256]) for k,v in kv],ids[-256:],len(ids)-256); m.set_attn_implementation(old); [h.remove() for h in hs]; idx=[]
    for s in S: s=s.clone(); s[:SINK]=9e9; s[-64:]=9e9; idx.append(s.topk(int(len(ids)*keep)).indices.sort().values)
    return idx
def rtlspec(kv,bk,bv):                          # exactly the RTL order: stored BF16 values minus static mean, then the bit-exact unit
    o=[]
    for l,(k,v) in enumerate(kv):
        r=[]
        for x,mu,b in ((k,MRK[l*D:(l+1)*D],bk),(v,MU[1][l*D:(l+1)*D],bv)): r.append(torch.cat([x[:SINK],torch.from_numpy(KV.roundtrip((x[SINK:]-mu).reshape(-1,128).numpy(),b)).reshape(-1,D)+mu]))
        o.append(tuple(r))
    return o
def kivi(kv):
    o=[]
    for k,v in kv:
        r=[]
        for c in k.split(64): lo,hi=c.amin(0),c.amax(0); st=(hi-lo).clamp_min(1e-7)/15; r.append(((c-lo)/st).round()*st+lo)
        lo,hi=v.amin(1,True),v.amax(1,True); st=(hi-lo).clamp_min(1e-7)/15; o.append((torch.cat(r),((v-lo)/st).round()*st+lo))
    return o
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
    out["squad"]=(torch.cat(ctx),[(T(f"Question: {r['question']}\nAnswer:"),T(" "+r["answers"]["text"][0])) for r in qs[:100]],"em")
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
NEW=["KIVI 4b","spec K4V2","spec K4V3","spec K4V4","KLT-layer fixed","KLT128 fixed","KLT64 fixed","KLT128/c6 fixed","KLT128/c4 fixed","layer-ec 10x","layer-ec 16x"]
CONF=["BF16","KIVI 4b","spec K4V2","KLT-layer fixed","KLT128 fixed","KLT128/r8 fixed","KLT128/nd fixed","tok 10x","tok 20x","dct 20x","dct 50x"]
if len(sys.argv)>4: CONF=["BF16","KIVI 4b","KLT128/r8@4 fixed","KLT128/nd8@4 fixed"]
I0=int(sys.argv[4]) if len(sys.argv)>4 else 0
Yc=fwd(cat(kvs(m,torch.cat([CAL[3][:P//2],CAL[11][:P//2]])))); STEP["dct",25]=step("dct",28.5); del Yc
res={}; print("ready",flush=True)
for i in range(I0,I0+NP):
    for task,(ctx,segs,kind) in build(i).items():
        if task=="math" and len(sys.argv)>3: continue
        t0=time.time(); kv=kvs(m,ctx); X=cat(kv); Y=fwd(X); base=None
        for cn in CONF:
            bits=16.; k2=kv
            sk=16*SINK/len(ctx)
            if cn=="KIVI 4b": k2=kivi(kv); bits=4.25+16/D
            elif cn.startswith("spec"): a,b=int(cn[6]),int(cn[8]); k2=rtlspec(kv,a,b); bits=(a+b)/2+.125+sk
            elif "/nd" in cn: o,per=fixed([rot(X),X[1]],*((UN8,SN,BN4) if "nd8" in cn else (UN,SN,BN)),3.,[MRK,MU[1]]); bits=per+sk; k2=[(o[0][:,l*D:(l+1)*D],o[1][:,l*D:(l+1)*D]) for l in range(L)]
            elif cn.endswith("fixed"): o,per=fixed(X,*{"KLT-layer":(UL,SL,BLF),"KLT128":(UB,SB,BBF),"KLT64":(U64,S64,B64),"KLT128/r8":(UQ[8],SB,BBF),"KLT128/r8@4":(UQ[8],SB,BB4),"KLT128/c6":(UQ[6],SB,BBF),"KLT128/c4":(UQ[4],SB,BBF)}[cn.split()[0]],3.); bits=per+sk; k2=uncat(o)
            elif cn.startswith("layer-ec"): o,per=layec(X,LS[int(cn[9:-1])]); bits=per+sk; k2=uncat(o)
            elif cn.startswith("RTL"): k2=uncat(rtl(X)); bits=3.125+16*SINK/len(ctx)*(1-3.125/16)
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
        print(i,task,len(ctx),"%.0fs"%(time.time()-t0),flush=True); json.dump(res,open(f"results/nd_{name}{"_"+str(I0) if I0 else ""}.json","w"))
