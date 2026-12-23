"""5x-and-beyond KV codec comparison. Rate counts payload + per-block side info against 16-bit storage.
Shared tables (means, bases, bit maps) are per model, not per token, and are reported separately."""
import sys, json, time
from common import *
name,NW,LP=sys.argv[1],int(sys.argv[2]),int(sys.argv[3]); DOM=sys.argv[4] if len(sys.argv)>4 else "wiki"; LC=256; CALN=2; random.seed(0)
m=load(name); L=m.config.num_hidden_layers; D=m.nk*m.hd; f16=lambda t:t.to(torch.float16).float()
cal=[kvs(m,m.ids[w*4096:(w+1)*4096]) for w in range(CALN)]; SINK=4
def G(b):                                       # MSE-optimal mid-rise step for a unit Gaussian
    x=torch.randn(100000,generator=torch.Generator().manual_seed(2)); return min((float(((( (x/s).floor().clamp(-2**(b-1),2**(b-1)-1)+.5)*s-x)**2).mean()),float(s)) for s in torch.logspace(-2,.4,200))[1]
STEP=torch.tensor([1.]+[G(b) for b in range(1,9)])
def had(n):
    H=torch.ones(1,1)
    while len(H)<n: H=torch.cat([torch.cat([H,H],1),torch.cat([H,-H],1)])
    return H/n**.5*(torch.randint(0,2,(n,),generator=torch.Generator().manual_seed(n))*2-1.)
HM={n:had(n) for n in (64,128)}
# calibration statistics, sink tokens excluded
def pre(x,j,der): return derot(m,x,0) if (j==0 and der) else x
ST={}
for der in (0,1):
    for l in range(L):
        for j in (0,1):
            x=torch.cat([pre(c[l][j],j,der)[SINK:] for c in cal]); mu=f16(x.mean(0)); y=x-mu; S,U=torch.linalg.eigh(y.T@y/len(y)); S,U=S.flip(0).clamp_min(1e-8),U.flip(1)
            ST[der,l,j]=(mu,S,U)
            if der:                             # der=2: same idea, but one small 128x128 basis per 128-value block
                A=y.T@y/len(y); SU=[torch.linalg.eigh(A[a:a+128,a:a+128]) for a in range(0,D,128)]; ST[2,l,j]=(mu,torch.cat([e[0] for e in SU]).clamp_min(1e-8),torch.block_diag(*[e[1] for e in SU]))
# per-tensor sensitivity: KL per unit of injected mean-square error
p0=m.ids[:4096]; c0=m.ids[4095:4096+LC]; k0=[(k[:4095],v[:4095]) for k,v in cal[0]]; r0=score(m,k0,c0,4095)
W=torch.zeros(L,2); gen=torch.Generator().manual_seed(3)
for l in range(L):
    for j in (0,1):
        q=list(k0); t=list(q[l]); mse=.1*ST[1,l,j][1].mean(); t[j]=t[j]+torch.randn(t[j].shape,generator=gen)*mse.sqrt(); q[l]=tuple(t)
        s=score(m,q,c0,4095); W[l,j]=((r0.exp()*(r0-s)).sum(-1).mean().clamp_min(1e-4)/mse)
def blocks(b,n,mean,tr,mode):                   # fixed-length block codec: n values, b bits each, 16-bit scale
    def f(x,l,j,s):
        mu=ST[0,l,j][0] if mean else 0.; y=x-mu; o=[]; bits=0
        for c in y.split(n,1):
            n1=c.shape[1]; H=HM.get(n1) if tr else None; z=c@H.T if tr else c
            st=f16(z.abs().amax(1,True)*2/2**b if mode=="max" else z.pow(2).mean(1,True).sqrt()*STEP[b]).clamp_min(1e-7)
            z=((z/st).floor().clamp(-2**(b-1),2**(b-1)-1)+.5)*st; o.append(z@H if tr else z); bits+=n1*b+16
        return torch.cat(o,1)+mu, bits/D
    return f
def alloc(target,sens,der):                     # static integer bits per component, one map per layer/tensor
    v=torch.stack([ST[der,l,j][1]*(W[l,j] if sens else 1/ST[der,l,j][1].mean()) for l in range(L) for j in (0,1)]); lo,hi=-60.,60.
    for _ in range(60):
        t=(lo+hi)/2; b=(.5*v.log2()-t).round().clamp(0,8); lo,hi=(t,hi) if b.mean()>target else (lo,t)
    return b.view(L,2,D)
def klt(target,sens=True,der=1,gain=True):
    GB=128 if der==2 else D; B=alloc(target-16/GB,sens,der); f_mults=(B>0).float().mean().item(); print('KLT',target,'der',der,'kept components %.3f'%f_mults,flush=True)
    def f(x,l,j,s):
        mu,S,U=ST[der,l,j]; b=B[l,j].long(); y=pre(x,j,der) if s==0 else x; z=((y-mu)@U)/S.sqrt(); on=b>0
        if not on.any(): return (rerot(m,mu.expand(len(x),D),0) if j==0 and der else mu.expand(len(x),D)), 0.
        zb=(z*on).view(len(z),-1,GB); g=f16((zb.pow(2).sum(2,True)/on.view(-1,GB).sum(1).clamp_min(1)[None,:,None]).sqrt()).expand_as(zb).reshape(z.shape).clamp_min(1e-6); st=STEP[b]; h=2.**(b-1)
        q=torch.where(on,((z/g/st).floor().clamp(-h,h-1)+.5)*st*g,0.)*S.sqrt(); o=q@U.T+mu
        return (rerot(m,o,0) if j==0 and der else o), b.float().mean().item()+16/GB
    return f
def ec(target,block=1):                         # KLT + uniform quantizer + static per-component entropy tables
    def lvl(z,l,j,lam): return (z/(lam/W[l,j].sqrt())).round().clamp(-127,127)
    Z={(l,j):(torch.cat([pre(c[l][j],j,1)[SINK:] for c in cal])-ST[1,l,j][0])@ST[1,l,j][2] for l in range(L) for j in (0,1)}
    def tab(q): h=torch.full((255,D),.02); h.scatter_add_(0,(q+127).long(),torch.ones_like(q)); return -(h/h.sum(0)).log2()
    lo,hi=-14.,8.
    for _ in range(14):
        t=(lo+hi)/2; r=sum(tab(q:=lvl(z[::8],l,j,2**t)).gather(0,(q+127).long()).mean().item() for (l,j),z in Z.items())/len(Z); lo,hi=(t,hi) if r>target else (lo,t)
    lam=2**hi; TB={k:tab(lvl(z,*k,lam)) for k,z in Z.items()}
    def f(x,l,j,s):
        mu,_,U=ST[1,l,j]; q=lvl((pre(x,j,1)-mu)@U,l,j,lam); o=q*(lam/W[l,j].sqrt())@U.T+mu
        f.tok.append(TB[l,j].gather(0,(q+127).long())[SINK:].sum(1)); return (rerot(m,o,0) if j==0 else o), TB[l,j].gather(0,(q+127).long())[SINK:].mean().item()
    f.tok=[]; return f
def lowrank(r):                                 # pure dimension reduction, kept coefficients in BF16
    def f(x,l,j,s):
        mu,_,U=ST[1,l,j]; U=U[:,:r]; o=((pre(x,j,1)-mu)@U).bfloat16().float()@U.T+mu; return (rerot(m,o,0) if j==0 else o),16*r/D
    return f
def kivi4(x,l,j,s):
    if j: lo,hi=x.amin(1,True),x.amax(1,True); st=(hi-lo).clamp_min(1e-7)/15; return ((x-lo)/st).round()*st+lo,4+32/D
    o=[]
    for c in x.split(64): lo,hi=c.amin(0),c.amax(0); st=(hi-lo).clamp_min(1e-7)/15; o.append(((c-lo)/st).round()*st+lo)
    return torch.cat(o),4.5
sys.path.insert(0,"../../model")
import kvc_model as KV, numpy as np
def rtl(bk,bv):                                 # the RTL thread's bit-exact model after static mean removal; heads packed, tokens paired if needed
    g=next(g for g in (1,2,4) if g*D%128==0)
    def f(x,l,j,s):
        mu=ST[0,l,j][0]; y=x-mu; y=torch.cat([y,y[-1:].expand(-len(y)%g,D)]); b=bv if j else bk
        return torch.from_numpy(KV.roundtrip(y.reshape(-1,128).numpy(),b)).reshape(-1,D)[:len(x)]+mu, KV.block_bits(b)/128
    return f
nosink=blocks(3,128,1,1,"rms")
C={"BF16":lambda x,l,j,s:(x,16.),"KIVI-style 4b":kivi4,
 "3b/128 max, no transform":blocks(3,128,0,0,"max"),"WHT128 3b max":blocks(3,128,0,1,"max"),"WHT128 3b rms":blocks(3,128,0,1,"rms"),
 "mean, 3b/128 rms, no transform":blocks(3,128,1,0,"rms"),"mean+WHT128 3b max":blocks(3,128,1,1,"max"),"mean+WHT128 3b rms":blocks(3,128,1,1,"rms"),"mean+WHT64 3b rms":blocks(3,64,1,1,"rms"),"mean+WHT128 3b rms, no sink bypass":nosink,"RTL model +mean K3V3":rtl(3,3),"RTL model +mean K4V2":rtl(4,2),
 "KLT fixed 5x, no sens":klt(3.1,False),"KLT fixed 5x, no derot":klt(3.1,True,0),"KLT fixed 5x":klt(3.1),"KLT fixed 6.4x":klt(2.5),"KLT fixed 8x":klt(2.),"KLT fixed 10x":klt(1.6),
 "KLT128 fixed 5x":klt(3.1,True,2),"KLT128 fixed 6.4x":klt(2.5,True,2),"KLT128 fixed 8x":klt(2.,True,2),"KLT128 fixed 10x":klt(1.6,True,2),"KLT+entropy 5x":ec(3.2),"KLT+entropy 8x":ec(2.),"KLT+entropy 12x":ec(1.33),"KLT+entropy 16x":ec(1.),"low-rank only 5x":lowrank(D//5)}
def enc(n,kv):
    o=[];b=0
    for l,t in enumerate(kv):
        r=[]
        for j in (0,1):
            y,bb=C[n](t[j],l,j,0); y=y.clone()
            if n not in RAW: y[:SINK]=t[j][:SINK]; bb=(bb*(len(y)-SINK)+16*SINK)/len(y)
            r.append(y); b+=bb
        o.append(tuple(r))
    return o,b/(2*L)
RAW={"BF16","KIVI-style 4b","3b/128 max, no transform","WHT128 3b max","WHT128 3b rms","mean+WHT128 3b rms, no sink bypass"}   # exactly as proposed: no sink bypass
EV,base=m.ids,CALN*4096
if DOM=="code":                                 # out-of-domain check: tables still come from Wikipedia text
    import glob,os; EV=m.tok("".join(open(f,errors="ignore").read() for f in sorted(glob.glob(os.path.dirname(os.__file__)+"/*.py"))[:60]),return_tensors="pt").input_ids[0]; base=0
CITY="Paris Rome Cairo Lima Oslo Delhi Seoul Quito Tunis Hanoi Dakar Perth".split(); T=lambda s:m.tok(s,return_tensors="pt",add_special_tokens=False).input_ids[0]
out={n:dict(nll=[],kl=[],top1=[],hit=[],bits=[]) for n in list(C)+["no prefix"]}; print("ready",flush=True)
for w in range(NW):
    t0=time.time(); s=base+w*((len(EV)-base-LP-LC-1)//NW); p,cont=EV[s:s+LP-1],EV[s+LP-1:s+LP+LC]
    ci=random.sample(CITY,8); co=[str(random.randint(10000,99999)) for _ in ci]; body=EV[s:s+LP-200]; st=len(body)//8
    hay=torch.cat([z for i in range(8) for z in (body[i*st:(i+1)*st],T(f"\nThe access code for {ci[i]} is {co[i]}.\n"))]); q=[];sp=[];n0=0
    for i in random.sample(range(8),8):
        a,fu=T(f"\nThe access code for {ci[i]} is"),T(f"\nThe access code for {ci[i]} is {co[i]}."); e=len(T(f"\nThe access code for {ci[i]} is {co[i]}")); sp.append((n0+len(a),n0+e)); q.append(fu); n0+=len(fu)
    q=torch.cat(q); kv,hk=kvs(m,p),kvs(m,hay); ref=None
    for n in out:
        if n=="no prefix": lp=m(cont[None]).logits[0].float().log_softmax(-1); hl=m(q[None]).logits[0]
        else:
            e,b=enc(n,kv); out[n]["bits"].append(b); lp=score(m,e,cont,len(p)); e,_=enc(n,hk); hl=score(m,e,q,len(hay))
        lp=lp[:-1]; tg=cont[1:]; ref=lp if ref is None else ref; o=out[n]
        o["nll"].append(-lp.gather(1,tg[:,None]).mean().item()); o["kl"].append((ref.exp()*(ref-lp)).sum(-1).mean().item()); o["top1"].append((lp.argmax(-1)==ref.argmax(-1)).float().mean().item())
        am=hl.argmax(-1); o["hit"].append(sum(bool((am[a-1:b-1]==q[a:b]).all()) for a,b in sp)/8)
    var={n:(lambda t:(t.mean().item()/D,t.quantile(.99).item()/D,t.max().item()/D))(torch.cat(C[n].tok)[::50]) for n in C if hasattr(C[n],"tok")}
    json.dump(dict(model=name,LP=LP,windows=w+1,lossless=[0],res={k:dict(v,bits=sum(v["bits"])/len(v["bits"]) if v["bits"] else None) for k,v in out.items()},token_bits_mean_p99_max=var),open(f"results/b_{name}_{LP}_{DOM}.json","w"),indent=1); print(f"win {w} {time.time()-t0:.0f}s",flush=True)
torch.save(dict(ST=ST,W=W),f"results/tables_{name}.pt")
