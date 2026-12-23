"""Check the hardware integer model and its quality.py adapter against the reference vectors. Usage: python kvmt.py <model>"""
import os,sys,time,numpy as np,torch,kvmq
n=sys.argv[1]; p=f"format-4p1/{n}_ref.npz"; r=np.load(p if os.path.exists(p) else p.replace("_ref","_ref16")); f=lambda a:(a.astype(np.uint32)<<16).view(np.float32)
c=kvmq.kvm_apply.Codec(f"format-4p1/{n}_tables.npz"); x=f(r["x_bf16"]); y=f(c(r["x_bf16"],r["pos"])); e=lambda o:np.sqrt(((o-x)**2).sum((-1,-2))/(x**2).sum((-1,-2))).mean(1)
print(n,"rel err integer",e(y),"float",e(r["rec_g8"]),"bits/value",c.bits_per_value,"ratio @4096 incl raw tokens %.3f"%(16/(c.bits_per_value+64/4096)))
z=torch.from_numpy(np.concatenate([x]*4,2)); t=time.time(); a=kvmq.run(z,n); print("1024 tokens %.1fs"%(time.time()-t), "bypass exact",torch.equal(a[:,:,:4],z[:,:,:4]))
s=np.arange(x.shape[2]); print("adapter equals direct call",np.array_equal(kvmq.run(torch.from_numpy(x),n).numpy()[:,:,4:],f(c(r["x_bf16"],s))[:,:,4:]))
