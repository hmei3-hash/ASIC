"""Freeze the measured 4.1x format (config "KLT128/r8@4 fixed" of hi3.py) into tables plus reference vectors.
Usage: python export4p1.py <model> [output directory]. Calibration and widths follow hi3.py exactly."""
import sys, glob, os, json, numpy as np
from common import *
name=sys.argv[1]; out=(sys.argv[2].rstrip("/") if len(sys.argv)>2 else "format-4p1")+"/"; P=4096; SINK=4
m=load(name); L=m.config.num_hidden_layers; D=m.nk*m.hd; f16=lambda t:t.to(torch.float16).float(); T=lambda s:m.tok(s,return_tensors="pt",add_special_tokens=False).input_ids[0]
rd=lambda p:pq.read_table(glob.glob(p,recursive=True)[0]).to_pylist()
code=T("".join(open(f,errors="ignore").read() for f in sorted(glob.glob(os.path.dirname(os.__file__)+"/*.py"))[:40]))
gsm=rd("data/gsm8k/main/train*"); agtr=rd("data/ag_news/**/train*"); gs=lambda r:f"Question: {r['question']}\nAnswer: {r['answer']}\n\n"
CAL=[m.ids[i*P:(i+1)*P] for i in range(10)]+[code[i*P:(i+1)*P] for i in range(4)]+[T("".join(gs(r) for r in gsm[2000:2060]))[:P],T("".join(f"Article: {r['text']}\n\n" for r in agtr[90000:90100]))[:P]]
c_=np.load(f"format-4p1/{name}_cal_min.npz"); MU,WT=[list(torch.from_numpy(c_[k])) for k in ("mu","wt")]    # means and sensitivity weights from hi.py
def cat(kv): return [torch.cat([derot(m,k,0) for k,_ in kv],1),torch.cat([v for _,v in kv],1)]
CS=[torch.zeros(L,D,D) for _ in "KV"]
for c in (1,4,11,14):
    X=cat(kvs(m,CAL[c]))
    for j in (0,1): y=((X[j][SINK:]-MU[j])*WT[j]).view(-1,L,D).transpose(0,1); CS[j]+=y.transpose(1,2)@y/4/y.shape[1]
def blk(C,n):
    e,u=torch.linalg.eigh(torch.stack([torch.stack([C[l][a:a+n,a:a+n] for a in range(0,D,n)]) for l in range(L)])); return u.flip(-1),e.flip(-1).clamp_min(1e-9)      # components sorted by falling variance inside each block
def G(b): x=torch.randn(100000,generator=torch.Generator().manual_seed(2)); return min((float(((((x/s).floor().clamp(-2**(b-1),2**(b-1)-1)+.5)*s-x)**2).mean()),float(s)) for s in torch.logspace(-2,.4,200))[1]
ST=torch.tensor([1.]+[G(b) for b in range(1,9)])
us=[blk(CS[j],128) for j in (0,1)]; S=torch.stack([e.flatten(1) for _,e in us])
lo,hi=-60.,60.
for _ in range(60): t=(lo+hi)/2; b=(.5*S.log2()-t).round().clamp(0,8); lo,hi=(t,hi) if b.mean()>3.8 else (lo,t)
B=b.long()
# hardware variant: 8 neighbouring components share a width; widths of a layer's K (or V) vector sum to an even number of bytes
gv=(.5*S.log2()).view(2,L,D//8,8).mean(-1); lo,hi=-60.,60.
for _ in range(60): t=(lo+hi)/2; b=(gv-t).round().clamp(0,8); lo,hi=(t,hi) if b.mean()>3.8 else (lo,t)
r_=gv-t-b                                                               # rounding residual: the group nearest to the next width fixes the parity
for j in (0,1):
    for l in range(L):
        if b[j,l].sum()%2:
            up=torch.where(b[j,l]<8,r_[j,l],-9.); dn=torch.where(b[j,l]>0,-r_[j,l],-9.)
            if up.max()>dn.max(): b[j,l,up.argmax()]+=1
            else: b[j,l,dn.argmax()]-=1
assert (b.sum(-1)%2==0).all(); BG=b.long().repeat_interleave(8,-1)
coef=[];cs=[]
for u,_ in us: c=u.abs().amax(-2,True)/127; coef.append((u/c.clamp_min(1e-9)).round()); cs.append(c)
coef,cs=torch.stack(coef),torch.stack(cs)                               # [2,L,nb,128 inputs,128 components]
w=torch.stack([x.view(L,D)[:,:1] for x in WT]); assert all((x.view(L,D)==x.view(L,D)[:,:1]).all() for x in WT)
nb=D//128; sd=(S.sqrt()/w).view(2,L,nb,128); W=B.view(2,L,nb,128); cs=cs.squeeze(-2)
WG=BG.view(2,L,nb,128); enc=cs/sd; dec,decg=[ST[x]*sd*cs*(x>0) for x in (W,WG)]; mu=torch.stack([x.view(L,D) for x in MU])
np.savez(out+f"{name}_tables.npz",width_g8=WG[...,::8].to(torch.uint8).numpy(),dec_mul_g8=decg.numpy(),coef_float=torch.stack([u for u,_ in us]).transpose(-1,-2).numpy(),std=sd.numpy(),heads=m.nk,head_dim=m.hd,coef=coef.transpose(-1,-2).to(torch.int8).numpy(),width=W.to(torch.uint8).numpy(),enc_mul=enc.numpy(),dec_mul=dec.numpy(),
    mean=mu.numpy().astype(np.float16),step=ST.numpy(),inv_freq=m.model.rotary_emb.inv_freq.float().numpy())
# reference vectors: held-out text, two token windows so that large RoPE positions are covered
ids=m.ids[60000:60000+P]; kv=kvs(m,ids); X=cat(kv); pos=torch.cat([torch.arange(128),torch.arange(P-128,P)])
def fixed(B):                                                           # the function whose accuracy was measured, hi3.py
    o=[];co=[];ga=[]
    for j in (0,1):
        U=torch.stack([torch.block_diag(*(coef[j,l]*cs[j,l][:,None])) for l in range(L)]); y=((X[j]-MU[j])*WT[j]).view(-1,L,D).transpose(0,1)
        b=B[j][:,None]; on=b>0; s=S[j].sqrt()[:,None]; z=(y@U)/s; zb=(z*on).view(L,-1,nb,128); g=f16((zb.pow(2).sum(3,True)/on.view(L,1,nb,128).sum(3,True).clamp_min(1)).sqrt()).clamp_min(1e-6)
        ge=g.expand_as(zb).reshape(z.shape); st=ST[b]; h=2.**(b-1); q=(z/ge/st).floor().clamp(-h,h-1); r=torch.where(on,(q+.5)*st*ge,0.)*s
        o.append(((r@U.transpose(1,2)).transpose(0,1).flatten(1)/WT[j]+MU[j])[pos]); co.append((q*on)[:,pos].view(L,-1,nb,128)); ga.append(g[:,pos,:,0])
    return o,co,ga
o,co,ga=fixed(B); og,cg,gg=fixed(BG); bf=lambda t:t.bfloat16().view(torch.int16).numpy().view(np.uint16); lay=lambda t:t.view(len(t),L,D).transpose(0,1)
raw=[torch.stack([x[j] for x in kv])[:,pos] for j in (0,1)]
kr=lambda o:torch.stack([torch.stack([rerot(m,torch.zeros(P,D).index_copy_(0,pos,lay(o[0])[l]),0)[pos] for l in range(L)]),lay(o[1])]).numpy()
np.savez(out+f"{name}_ref.npz",pos=pos.numpy(),x_bf16=bf(torch.stack(raw)),k_derot=lay(X[0][pos]).numpy(),code=torch.stack(co).to(torch.int16).numpy(),gain_fp16=torch.stack(ga).numpy().astype(np.float16),
    rec=kr(o),code_g8=torch.stack(cg).to(torch.int16).numpy(),gain_fp16_g8=torch.stack(gg).numpy().astype(np.float16),rec_g8=kr(og))
pay=W.sum(-1); print(name,"L,D,blocks",L,D,nb,"mean width %.4f"%W.float().mean(),"ratio incl. 4 raw tokens @4096: %.3f"%(16/(W.float().mean()+.125+16*SINK/P)),"block payload bits K",pay[0].min().item(),pay[0].max().item(),"V",pay[1].min().item(),pay[1].max().item(),"zero-width K/V",(W[0]==0).sum().item(),(W[1]==0).sum().item())
print("g8: mean width %.4f"%WG.float().mean(),"zero-width K/V",(WG[0]==0).sum().item(),(WG[1]==0).sum().item(),"| vector bytes incl. gains K",(WG[0].sum((-1,-2))//8+2*nb).tolist(),"V",(WG[1].sum((-1,-2))//8+2*nb).tolist())
