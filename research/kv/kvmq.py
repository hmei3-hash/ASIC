"""quality.py adapter for the bit-exact hardware model of the 4.1x unit in model/."""
import os, sys, numpy as np, torch
from concurrent.futures import ThreadPoolExecutor
sys.path.insert(0,os.path.join(os.path.dirname(os.path.abspath(__file__)),"..","..","model")); import kvm_apply
C={}; NT=int(os.environ.get("THREADS","4"))
def run(x,name):
    c=C.get(name) or C.setdefault(name,kvm_apply.Codec(f"format-4p1/{name}_tables.npz"))
    b=x.bfloat16().view(torch.int16).numpy().view(np.uint16); assert torch.equal(x.bfloat16().float(),x)
    ps=np.array_split(np.arange(b.shape[2]),max(1,b.shape[2]//256))
    with ThreadPoolExecutor(NT) as p: y=np.concatenate(list(p.map(lambda q:c(b[:,:,q],q),ps)),2)
    y[:,:,:4]=b[:,:,:4]; return torch.from_numpy(y.view(np.int16).copy()).view(torch.bfloat16).float()
