"""Accuracy of a 4.1x-format codec on the same questions as nd.py (rounds 6-11 by default), paired with the results stored in nd_<model>_6.json.
Usage: python quality.py <model> [codec] [first] [rounds]. codec: g8 (default), comp, or module:function taking (K,V stacked [2,L,T,D] BF16-valued float32, model) and returning the same shape."""
import sys, json, time, glob, os, importlib, numpy as np
from common import *
torch.set_num_threads(int(os.environ.get("THREADS","4")))
name=sys.argv[1]; CD=(sys.argv+["g8"])[2]; I0=int(sys.argv[3]) if len(sys.argv)>3 else 6; NP=int(sys.argv[4]) if len(sys.argv)>4 else 6; P=4096; SINK=4
m=load(name); L=m.config.num_hidden_layers; D=m.nk*m.hd; nb=D//128; T=lambda s:m.tok(s,return_tensors="pt",add_special_tokens=False).input_ids[0]
rd=lambda p:pq.read_table(glob.glob(p,recursive=True)[0]).to_pylist()
gsm=rd("data/gsm8k/main/train*"); gsmt=rd("data/gsm8k/main/test*"); sq=rd("data/squad/**/validation*"); agtr=rd("data/ag_news/**/train*"); agte=rd("data/ag_news/**/test*")
gs=lambda r:f"Question: {r['question']}\nAnswer: {r['answer']}\n\n"
if ":" in CD:
    a,b=CD.split(":"); sys.path.insert(0,os.path.dirname(a) or "."); fn=getattr(importlib.import_module(os.path.basename(a)),b); codec=lambda x:fn(x,name)
else:
    t=np.load(f"format-4p1/{name}_tables.npz"); g=CD=="g8"; tt=lambda k:torch.from_numpy(t[k]).float()
    C,E,Q,M,S=tt("coef"),tt("enc_mul"),tt("dec_mul_g8" if g else "dec_mul"),tt("mean"),tt("step"); W=torch.from_numpy(t["width_g8" if g else "width"]).long(); W=W.repeat_interleave(8,-1) if g else W
    def codec(x):
        y=x.clone(); on=(W>0)[:,:,None]; h=2.**(W-1)[:,:,None]
        for l in range(L): y[0,l]=derot(m,x[0,l],0)
        z=(y-M[:,:,None]).view(2,L,-1,nb,128).transpose(2,3)@C.transpose(-1,-2)*E[:,:,:,None]; o=on.transpose(2,3); h=h.transpose(2,3); z=z*o
        g=(z.pow(2).sum(-1,True)/o.sum(-1,True)).sqrt().half().float(); q=((z/g/S[W][:,:,:,None]).floor().clamp(-h,h-1)+.5)*o
        r=((q*g*Q[:,:,:,None])@C).transpose(2,3).reshape(y.shape)+M[:,:,None]
        for l in range(L): r[0,l]=rerot(m,r[0,l],0)
        r[:,:,:SINK]=x[:,:,:SINK]; return r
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
old=json.load(open(f"results/nd_{name}_6.json")); res={}
for i in range(I0,I0+NP):
    for task,(ctx,segs,kind) in build(i).items():
        if task=="math": continue
        t0=time.time(); kv=kvs(m,ctx); r=codec(torch.stack([torch.stack([x[j] for x in kv]) for j in (0,1)])); base=None
        for cn,k2 in (("BF16",kv),(CD,[(r[0,l],r[1,l]) for l in range(L)])):
            lg=ask(k2,len(ctx),segs); e=res.setdefault(task,{}).setdefault(cn,dict(hit=[],nll=[])); lp=[x.log_softmax(-1) for x in lg]
            e["nll"]+=[-(a.gather(1,s[1][:,None])).mean().item() for a,s in zip(lp,segs)]
            if kind=="em": e["hit"]+=[int((a.argmax(-1)==s[1]).all()) for a,s in zip(lg,segs)]
            if kind=="cls": e["hit"]+=[int(LT[a[0,LT].argmax()]==s[1][0]) for a,s in zip(lg,segs)]
        print(i,task,len(ctx),"%.0fs"%(time.time()-t0),flush=True); json.dump(res,open(f"results/q_{name}_{os.path.basename(CD).replace(':','.')}_{I0}.json","w"))
