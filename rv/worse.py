"""worse.py LABEL C HEAD OTHER: scripts where OTHER answers as C further than HEAD does."""
import sys, collections, re
def load(f):
    d,k={},None
    for l in open(f,errors='replace'):
        l=re.sub(r'  *',' ',l.rstrip('\n')).replace(' \t','\t').rstrip(); l=re.sub(r'^1 database is locked','5 database is locked',l)
        if l.startswith('=== '): k=l[4:]; d[k]=[]
        elif k: d[k].append(l)
    return d
lab=sys.argv[1]; c,h,o=map(load,sys.argv[2:5])
first=lambda x,y: next((i for i,(p,q) in enumerate(zip(x,y)) if p!=q and sorted(p.split('\t')[0].split(' '))!=sorted(q.split('\t')[0].split(' '))),None if len(x)==len(y) else min(len(x),len(y)))
w=[]
for k,x in c.items():
    if k not in o or k not in h: continue
    a,b=first(x,h[k]),first(x,o[k])
    if a is not None and (b is None or b>a): w.append((k,a))
print(lab,len(w),'scripts match C further on the other version than on the head')
g=collections.defaultdict(list)
for k,a in w:
    q=h[k][a] if a<len(h[k]) else 'missing'; g[q.split('\t')[0][:70],q.split('<- ')[-1][:40]].append((k,c[k][a] if a<len(c[k]) else '-',q))
for z,l in sorted(g.items(),key=lambda x:-len(x[1]))[:45]: print(len(l),'|',l[0][0],'| C:',l[0][1][:120],'| head:',l[0][2][:160])
