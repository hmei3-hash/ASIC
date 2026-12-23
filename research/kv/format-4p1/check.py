"""Independent numpy encoder/decoder for the 4.1x format. Usage: python check.py <model> [g8]"""
import sys, os, numpy as np
d=os.path.dirname(os.path.abspath(__file__))+"/"; n=sys.argv[1]; g8="_g8" if "g8" in sys.argv else ""; t=np.load(d+n+"_tables.npz"); f=d+n+"_ref.npz"; r=np.load(f if os.path.exists(f) else d+n+"_ref16.npz")
C=t["coef"].astype(np.float64); W=t["width"+g8].astype(int); W=W.repeat(8,-1) if g8 else W; E=t["enc_mul"].astype(np.float64); Q=t["dec_mul"+g8].astype(np.float64); M=t["mean"].astype(np.float64); S=t["step"].astype(np.float64)
_,L,nb,_,_=C.shape; D=nb*128; hd=2*len(t["inv_freq"]); pos=r["pos"]
x=(r["x_bf16"].astype(np.uint32)<<16).view(np.float32).astype(np.float64)
th=pos[:,None]*t["inv_freq"].astype(np.float64)[None]; c,s=np.cos(th)[:,None],np.sin(th)[:,None]
def rot(k,sg):                                   # pair (i, i+hd/2) inside each head
    y=k.reshape(L,len(pos),-1,hd); a,b=y[...,:hd//2],y[...,hd//2:]; return np.concatenate([a*c-sg*b*s,b*c+sg*a*s],-1).reshape(k.shape)
y=np.stack([rot(x[0],-1),x[1]]); on=(W>0)[:,:,None]
z=np.einsum("jlbci,jltbi->jltbc",C,(y-M[:,:,None]).reshape(2,L,-1,nb,128))*E[:,:,None]*on
g=np.sqrt((z**2).sum(-1)/on.sum(-1)).astype(np.float16)
h=2.**(W-1)[:,:,None]; q=np.where(on,np.clip(np.floor(z/g[...,None]/S[W][:,:,None]),-h,h-1),0)
ref=r["code"+g8]; print("encoder: codes equal %.6f%%, max code difference %d, gains equal %.4f%%"%((q==ref).mean()*100,abs(q-ref).max(),(g==r["gain_fp16"+g8]).mean()*100))
v=np.where(on,ref+.5,0)*Q[:,:,None]*r["gain_fp16"+g8].astype(np.float64)[...,None]          # decode from the reference codes
o=np.einsum("jlbci,jltbc->jltbi",C,v).reshape(2,L,-1,D)+M[:,:,None]; o[0]=rot(o[0],1)
e=o-r["rec"+g8]; print("decoder: max abs error %.2e, relative rms %.2e"%(abs(e).max(),np.sqrt((e**2).mean()/(r["rec"+g8]**2).mean())))
b=lambda a:np.sqrt((a**2).sum((-1,-2))/((x-M[:,:,None]*0)**2).sum((-1,-2)))
print("codec relative rms error vs BF16 input, K %.3f V %.3f (mean over layers)"%tuple(b(r["rec"+g8]-x).mean(1)))
