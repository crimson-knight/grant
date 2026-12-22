. rv/env.sh
for v in head base; do b $v shut; b $v cost --release; done
sed -i.bak 's/^require.*adapter.*grant_engine.*/&/' /dev/null 2>/dev/null
for v in base head; do echo "##### shut $v"; ./shut-$v 2>&1 | cut -c1-260; done
for i in 1 2 3 4 5; do for v in base head; do ./cost-$v grant | sed "s/^/$v	/" >> out/cost.txt; done; done; ./cost-head c | sed "s/^/C	/" >> out/cost.txt
python3 - <<'P'
import collections
d=collections.defaultdict(list)
for l in open('out/cost.txt'):
    v,n,w,c,b=l.rstrip().split('\t'); d[n,v].append((float(c),float(w),float(b)))
print("CPU us (lowest of 5) base head C | allocated bytes base head")
for n in dict.fromkeys(k[0] for k in d):
    g=lambda v:min(d[n,v])
    print(f"{n:44} {g('base')[0]:8.3f} {g('head')[0]:8.3f} {g('C')[0]:8.3f} | {g('base')[2]:9.0f} {g('head')[2]:9.0f}")
P
