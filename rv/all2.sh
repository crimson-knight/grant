. rv/env.sh
b head att; b base att; [ -x att-head ] && [ -x att-base ] || exit 1; ls -la att-head att-base | cut -c20-
one(){ # name file
  for v in c:c:head grant:c:head grant:c:base grant:grant:head c:grant:head; do IFS=: read -r me ot ve <<< "$v"; ./att-$ve $me $ot < $2 > out/$1-$me-$ot-$ve.txt 2> out/$1-$me-$ot-$ve.err; done
  python3 rv/grp.py out/$1-c-c-head.txt out/$1-grant-c-head.txt out/$1-grant-c-base.txt ${3:-25}; }
one fresh rv/fresh.txt 40; head -c 25000 out/fresh.cmp; head -30 out/fresh-gg.cmp
one fresh rv/fresh.txt 30; one fixed rv/fixed.txt 60
for k in reads twiceread writes walwrites twice; do python3 rv/gen.py $k 20000 2500 > out/$k.in; one $k out/$k.in 40; done
echo "### pool"; for v in base head; do b $v shut; ./shut-$v 2>&1 | grep "^pool"; done
