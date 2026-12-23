import json,sys,statistics as S
for f in sys.argv[1:]:
    d=json.load(open(f)); print(f"\n{d['model']} prefix={d['LP']} windows={d['windows']} lossless ratio {S.mean(d['lossless']):.3f}")
    b=(d['res'].get('none') or d['res']['BF16'])['nll']
    for n,o in d['res'].items():
        dn=[x-y for x,y in zip(o['nll'],b)]; se=S.stdev(dn)/len(dn)**.5 if len(dn)>1 else 0
        print(f"{n:32s} ratio {16/o['bits'] if o['bits'] else 0:5.2f}  dNLL {S.mean(dn):+.4f}±{se:.4f}  KL {S.mean(o['kl']):.4f}  top1 {S.mean(o['top1']):.3f}  needle {S.mean(o['hit']):.3f}")
