"""KV-cache codec screen: prefill a prefix, encode/decode its KV cache, then score text and
retrieval that depend on it. Every codec sees the same prefix cache and the same continuation."""
import sys, json, time, random, torch, pyarrow.parquet as pq
from transformers import AutoModelForCausalLM, AutoTokenizer, DynamicCache
name, NWIN, LP, LC = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), 256
torch.set_num_threads(2); torch.set_grad_enabled(False); random.seed(0)
tok = AutoTokenizer.from_pretrained("models/"+name)
model = AutoModelForCausalLM.from_pretrained("models/"+name, dtype=torch.bfloat16).eval()
text = "".join(pq.read_table("data/wikitext-103-raw-v1/test-00000-of-00001.parquet")["text"].to_pylist())
ids = tok(text, return_tensors="pt").input_ids[0]
CAL = 4096                                   # calibration tokens, never scored
hd = model.config.hidden_size // model.config.num_attention_heads

def hadamard(n):
    H = torch.ones(1,1)
    while H.shape[0] < n: H = torch.cat([torch.cat([H,H],1), torch.cat([H,-H],1)],0)
    return H / n**.5
g = torch.Generator().manual_seed(1)
R = hadamard(hd) * (torch.randint(0,2,(hd,),generator=g)*2-1.)   # sign flips then Hadamard
def gauss_step(b):                            # MSE-optimal uniform mid-rise step for N(0,1)
    x = torch.randn(200000, generator=torch.Generator().manual_seed(2)); best=(9,0)
    for s in torch.linspace(.02,1.6,400):
        q = (torch.floor(x/s).clamp(-2**(b-1),2**(b-1)-1)+.5)*s; best=min(best,(float(((q-x)**2).mean()),float(s)))
    return best[1]
STEP = {b:gauss_step(b) for b in (2,3,4,5)}
f16 = lambda t: t.to(torch.float16).float()
# x: [1, heads, tokens, dim]; each returns (decoded, stored bits per element incl. side info)
def minmax(x,b,dim=-1,n=None):
    lo,hi = f16(x.amin(dim,True)), f16(x.amax(dim,True)); s=f16((hi-lo)/(2**b-1)).clamp_min(1e-7)
    return ((x-lo)/s).round().clamp(0,2**b-1)*s+lo, b+32/(n or x.shape[dim])
def kivi(x,b,isk):                            # keys per channel over 64-token groups, values per token
    if not isk: return minmax(x,b)
    return torch.cat([minmax(c,b,2)[0] for c in x.split(64,2)],2), b+32/64
def rot(x,b,mu=None):                         # one token/head = one fixed-length, independent block
    y = x if mu is None else x-mu
    y = y@R.T; r = f16(y.pow(2).mean(-1,True).sqrt()).clamp_min(1e-6)
    q = (torch.floor(y/r/STEP[b]).clamp(-2**(b-1),2**(b-1)-1)+.5)*STEP[b]*r
    q = q@R
    return (q if mu is None else q+mu), b+16/x.shape[-1]
C = {"none":lambda x,k,m:(x,16.)}
for b in (8,4,3,2): C[f"minmax{b}"]=lambda x,k,m,b=b:minmax(x,b)
for b in (4,2): C[f"kivi{b}"]=lambda x,k,m,b=b:kivi(x,b,k)
for b in (4,3,2): C[f"rot{b}"]=lambda x,k,m,b=b:rot(x,b)
for kb,vb in ((4,4),(4,3),(3,3),(4,2),(3,2),(2,2)): C[f"mean+rot K{kb}V{vb}"]=lambda x,k,m,kb=kb,vb=vb:rot(x,kb if k else vb,m)

def prefill(p):
    c = DynamicCache(); model(p[None], past_key_values=c, logits_to_keep=1, use_cache=True)
    return [(l.keys.float(), l.values.float()) for l in c.layers]
def run(kv,cont,P):
    c = DynamicCache()
    for i,(k,v) in enumerate(kv): c.update(k.bfloat16(), v.bfloat16(), i)
    pos = torch.arange(P,P+len(cont))[None]
    return model(cont[None], past_key_values=c, position_ids=pos, use_cache=True).logits[0].float().log_softmax(-1)
cal = prefill(ids[:CAL]); MU = [(f16(k[:,:,16:].mean(2,True)), f16(v[:,:,16:].mean(2,True))) for k,v in cal]
def lossless(kv):                             # SplitZip-style: 16 commonest BF16 exponents, 4-bit code, escapes
    H=torch.zeros(256); n=0
    for t in [t for p in cal for t in p]: H+=torch.bincount(((t.bfloat16().view(torch.int16).int()>>7)&255).flatten(),minlength=256)
    top=H.topk(16).indices; cov=n=0
    for t in [t for p in kv for t in p]:
        e=((t.bfloat16().view(torch.int16).int()>>7)&255); cov+=torch.isin(e,top).sum().item(); n+=e.numel()
    return 16/(12+(1-cov/n)*24)               # escape = 16-bit position + 8-bit exponent
CITY="Paris Rome Cairo Lima Oslo Delhi Seoul Quito Tunis Hanoi Dakar Perth".split()
out={n:dict(nll=[],kl=[],top1=[],hit=[],bits=None) for n in list(C)+["no prefix"]}; ll=[]
for w in range(NWIN):
    t0=time.time(); s=CAL+w*((len(ids)-CAL-LP-LC-1)//NWIN)
    p,cont=ids[s:s+LP],ids[s+LP-1:s+LP+LC]     # last prefix token is re-fed as first continuation token
    kv=prefill(p[:-1]); ll.append(lossless(kv))
    cities=random.sample(CITY,8); codes=[str(random.randint(10000,99999)) for _ in cities]
    hay=[]; body=ids[s:s+LP-200]; step=len(body)//8
    for i in range(8): hay+= [body[i*step:(i+1)*step], tok(f"\nThe access code for {cities[i]} is {codes[i]}.\n",return_tensors="pt",add_special_tokens=False).input_ids[0]]
    hay=torch.cat(hay); hkv=prefill(hay)
    order=random.sample(range(8),8); q=[]; spans=[]
    for i in order:
        a=tok(f"\nThe access code for {cities[i]} is",add_special_tokens=False).input_ids; full=tok(f"\nThe access code for {cities[i]} is {codes[i]}",add_special_tokens=False).input_ids
        assert full[:len(a)]==a; spans.append((len(q)+len(a),len(q)+len(full))); q+=full+tok(".",add_special_tokens=False).input_ids
    q=torch.tensor(q); ref=None
    for n in out:
        if n=="no prefix": lp=model(cont[None]).logits[0].float().log_softmax(-1); hl=model(q[None]).logits[0]
        else:
            enc=lambda kv:[(C[n](k,True,m[0]),C[n](v,False,m[1])) for (k,v),m in zip(kv,MU)]
            e=enc(kv); out[n]["bits"]=sum(a[1]+b[1] for a,b in e)/(2*len(e))
            lp=run([(a[0],b[0]) for a,b in e],cont,len(p)-1); hl=run([(a[0],b[0]) for a,b in enc(hkv)],q,len(hay))
        lp=lp[:-1]; tgt=cont[1:]
        if ref is None: ref=lp
        o=out[n]; o["nll"].append(-lp.gather(1,tgt[:,None]).mean().item()); o["kl"].append((ref.exp()*(ref-lp)).sum(-1).mean().item())
        o["top1"].append((lp.argmax(-1)==ref.argmax(-1)).float().mean().item())
        am=hl.argmax(-1); o["hit"].append(sum(bool((am[a-1:b-1]==q[a:b]).all()) for a,b in spans)/8)
    print(f"win {w} {time.time()-t0:.0f}s",flush=True)
    json.dump(dict(model=name,LP=LP,windows=w+1,lossless=ll,res=out),open(f"results/{name}_{LP}.json","w"))
