"""Task sanity check: accuracy with and without the context. Usage: python base.py <model>"""
import sys; sys.argv=["x",sys.argv[1],"0"]; src=open("hi.py").read(); a,b=src.split("DC=dct(PAGE)")[0],"# ---------- tasks"+src.split("# ---------- tasks")[1].split("CONF=")[0]
a=a.split("# ---------- calibration")[0]; exec(a+b)
for t,(ctx,segs,kind) in build(0).items():
    lg=ask(kvs(m,ctx),len(ctx),segs); lgn=ask(kvs(m,ctx[:8]),8,segs)
    f=lambda L:sum((int((x.argmax(-1)==s[1]).all()) if kind=="em" else int(LT[x[0,LT].argmax()]==s[1][0]) if kind=="cls" else 0) for x,s in zip(L,segs))/len(segs)
    print(t,len(ctx),"with context %.2f  without %.2f"%(f(lg),f(lgn)),flush=True)
