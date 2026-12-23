import math, random, torch, pyarrow.parquet as pq
from transformers import AutoModelForCausalLM, AutoTokenizer, DynamicCache
torch.set_grad_enabled(False); torch.set_num_threads(4)
def load(name):
    m=AutoModelForCausalLM.from_pretrained("models/"+name,dtype=torch.bfloat16).eval(); m.tok=AutoTokenizer.from_pretrained("models/"+name)
    m.ids=m.tok("".join(pq.read_table("data/wikitext-103-raw-v1/test-00000-of-00001.parquet")["text"].to_pylist()),return_tensors="pt").input_ids[0]
    m.hd=m.config.hidden_size//m.config.num_attention_heads; m.nk=m.config.num_key_value_heads; return m
flat=lambda t:t[0].transpose(0,1).flatten(1).float()                  # [1,h,T,d] -> [T,h*d]
def kvs(m,p):
    c=DynamicCache(); m(p[None],past_key_values=c,logits_to_keep=1,use_cache=True); return [(flat(l.keys),flat(l.values)) for l in c.layers]
def rope(m,x,start,sign):
    T=len(x); y=x.view(T,m.nk,m.hd); cos,sin=m.model.rotary_emb(torch.zeros(1,dtype=torch.float32),torch.arange(start,start+T)[None])
    cos,sin=cos[0,:,None].float(),sign*sin[0,:,None].float(); a,b=y.chunk(2,-1); return (y*cos+torch.cat([-b,a],-1)*sin).flatten(1)
derot=lambda m,x,s:rope(m,x,s,-1); rerot=lambda m,x,s:rope(m,x,s,1)
def score(m,kv,cont,P):
    c=DynamicCache(); f=lambda t:t.view(len(t),m.nk,m.hd).transpose(0,1)[None].bfloat16()
    for i,(k,v) in enumerate(kv): c.update(f(k),f(v),i)
    return m(cont[None],past_key_values=c,position_ids=torch.arange(P,P+len(cont))[None],use_cache=True).logits[0].float().log_softmax(-1)
