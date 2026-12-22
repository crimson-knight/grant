# group.py LOG   The plain-use findings of a run, grouped, and the attached-file scripts that differ from C.
import re,sys
g=None;d={}
for l in open(sys.argv[1]):
    if l.startswith('== '): g=l.split(':')[0][3:]; continue
    if g and l.startswith('   '):
        p=[x.strip() for x in l.strip().split(' | ')]; d.setdefault(g,{}).setdefault(' | '.join(p[2:])[:420],[]).append(p[0])
for g in ('STOPPED WORKING','changed, other than C'):
    print('#####',g,sum(map(len,d.get(g,{}).values())))
    for r,l in d.get(g,{}).items():
        if not r.startswith('file '): print(f'- [{len(l)}] {r}')
cur=None
for l in open(sys.argv[1]):
    if re.match(r'UTF-\S+ (wal|delete) ',l): cur=l.strip()
    elif l.startswith('     merged: DIFFERS'): print('attached:',cur,l.strip()[:300])
