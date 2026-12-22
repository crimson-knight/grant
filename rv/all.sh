. rv/env.sh
b head att; b base att; [ -x att-head ] && [ -x att-base ] || exit 1; ls -la att-head att-base | cut -c20-
one(){ # name file
  for v in c:c:head grant:c:head grant:c:base grant:grant:head c:grant:head; do IFS=: read -r me ot ve <<< "$v"; ./att-$ve $me $ot < $2 > out/$1-$me-$ot-$ve.txt 2> out/$1-$me-$ot-$ve.err; done
  python3 rv/cmp.py out/$1-c-c-head.txt out/$1-grant-c-head.txt out/$1-grant-c-base.txt ${3:-12} > out/$1.cmp; python3 rv/cmp.py out/$1-c-grant-head.txt out/$1-grant-grant-head.txt out/$1-grant-c-base.txt 6 > out/$1-gg.cmp; }
one fresh rv/fresh.txt 40; head -c 25000 out/fresh.cmp; head -30 out/fresh-gg.cmp
one fixed rv/fixed.txt; head -c 30000 out/fixed.cmp; head -40 out/fixed-gg.cmp
for k in reads writes twice walwrites; do python3 rv/gen.py $k 1000 1500 > out/$k.in; one $k out/$k.in; head -c 7000 out/$k.cmp; head -1 out/$k-gg.cmp; done
echo "######## close, pool, cost"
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
