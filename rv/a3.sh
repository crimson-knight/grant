. rv/env.sh
b head att; b base att; [ -x att-head ] && [ -x att-base ] || exit 1; ls -la att-head att-base | cut -c20-
one(){ # name file
  for v in c:c:head grant:c:head grant:c:base grant:grant:head c:grant:head; do IFS=: read -r me ot ve <<< "$v"; ./att-$ve $me $ot < $2 > out/$1-$me-$ot-$ve.txt 2> out/$1-$me-$ot-$ve.err; done
  python3 rv/cmp.py out/$1-c-c-head.txt out/$1-grant-c-head.txt out/$1-grant-c-base.txt ${3:-12} > out/$1.cmp; python3 rv/cmp.py out/$1-c-grant-head.txt out/$1-grant-grant-head.txt out/$1-grant-c-base.txt 6 > out/$1-gg.cmp; }
one fixed rv/fixed.txt; head -c 30000 out/fixed.cmp; head -40 out/fixed-gg.cmp
for k in reads writes twice walwrites; do python3 rv/gen.py $k 1000 1500 > out/$k.in; one $k out/$k.in; head -c 7000 out/$k.cmp; head -1 out/$k-gg.cmp; done
one fresh rv/fresh.txt 40; head -c 40000 out/fresh.cmp; head -30 out/fresh-gg.cmp
