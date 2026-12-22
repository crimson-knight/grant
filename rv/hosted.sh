set -uo pipefail; exec </dev/null; ulimit -n 65536 || true
ROOT="$PWD"; mkdir -p out; export TMPDIR=$(mktemp -d /dev/shm/g524.XXXX) CRYSTAL=crystal; T=$TMPDIR
export CRYSTAL_LIBRARY_PATH=$(scripts/build_reference_sqlite.sh "$ROOT/ref"); C=$ROOT/ref/sqlite-amalgamation-3510000/sqlite3
for x in head:${HEAD_SHA:-7ddf2e311545223a59be328890259a6cf752820b} prev:${PREV_SHA:-cbea9895ab8152e15c5d203c0afd10c67b52cb19} base:db1babb92c5d6ab76b08057ab7ce5b3dfaa565d6; do
  git fetch -q origin ${x#*:}; mkdir -p v/${x%%:*}/spec; git archive ${x#*:} src shard.yml shard.lock | tar x -C v/${x%%:*}; cp -R spec/support v/${x%%:*}/spec/; done
[ -d v/strict ] || { cp -R v/head v/strict; python3 rv/strict.py v/strict; }
b(){ ENGINE_ROOT=../v/$1 crystal build ${3:-} rv/$2.cr -o $ROOT/$2-$1 > out/build-$2-$1.log 2>&1 || { echo "BUILD FAILED $2 $1"; tail -15 out/build-$2-$1.log; exit 1; }; }
run(){ ./att-$1 $2 c < $4 > out/$3-$2-$1.txt 2> out/$3-$2-$1.err || echo "$3 $1 $2 ended with an error: $(tail -2 out/$3-$2-$1.err | cut -c1-300)"; }
corpus(){ run head c $1 $2 & run head grant $1 $2 & run prev grant $1 $2 & run base grant $1 $2 & wait
  python3 rv/grp.py out/$1-c-head.txt out/$1-grant-head.txt out/$1-grant-base.txt ${3:-60}
  python3 rv/worse.py "$1, against 0.32.2:" out/$1-c-head.txt out/$1-grant-head.txt out/$1-grant-base.txt; python3 rv/worse.py "$1, against the version before:" out/$1-c-head.txt out/$1-grant-head.txt out/$1-grant-prev.txt
  echo "internal errors: base $(grep -c 'internal error' out/$1-grant-base.txt) head $(grep -c 'internal error' out/$1-grant-head.txt)"; grep -h 'internal error' out/$1-grant-head.txt | sed 's/page [0-9]*/page N/' | sort | uniq -c | sort -rn | head -40; }
case $1 in
seeds) b head srv; python3 -I rv/m.py $C "$T" head 400 | cut -c1-1100;;
guard) for v in head prev base strict; do b $v att & done; wait; python3 rv/gen_guard.py > out/guard.in; corpus guard out/guard.in 60
  STRICT_LOG=$ROOT/out/strict.txt ./att-strict grant c < out/guard.in > /dev/null; echo "== reads outside a read, cached pages too"; cut -d'<' -f1-6 out/strict.txt | sort | uniq -c | sort -rn | head -60;;
third) for v in head prev base strict; do b $v att & done; wait; python3 rv/gen_third.py > out/third.in; corpus third out/third.in 40; STRICT_LOG=$ROOT/out/strict.txt ./att-strict grant c < out/third.in > /dev/null; echo "== reads outside a read"; cut -d"<" -f1-6 out/strict.txt | sort | uniq -c | sort -rn | head -40;;
narrow) for v in head prev base strict; do b $v att & done; wait; python3 rv/gen_narrow.py > out/narrow.in; corpus narrow out/narrow.in 70; STRICT_LOG=$ROOT/out/strict.txt ./att-strict grant c < out/narrow.in > /dev/null; echo "== reads outside a read"; cut -d"<" -f1-6 out/strict.txt | sort | uniq -c | sort -rn | head -40;;
open) for v in head prev base; do b $v att & done; wait; python3 rv/gen_open.py > out/open.in; corpus open out/open.in 60; grep -h 'integrity_check$' out/open-grant-*.txt | sort | uniq -c;;
open2) for v in head base; do b $v att & done; wait; cp att-base att-prev; python3 rv/gen_open2.py > out/open2.in; corpus open2 out/open2.in 60;;
weigh) for v in head base; do b $v att & done; wait; cp att-base att-prev; python3 rv/gen_weigh.py > out/weigh.in; corpus weigh out/weigh.in 60;;
files) for v in head prev base strict; do b $v att & done; wait; python3 rv/gen_files.py 1 6000 > out/files.in; python3 rv/gen_files.py 1 6000 quiet > out/quiet.in; corpus files out/files.in 60; corpus quiet out/quiet.in 60; cat out/{files,quiet}.in > out/every.in; STRICT_LOG=$ROOT/out/strict.txt ./att-strict grant c < out/every.in > /dev/null; echo "== reads outside a read"; cut -d'<' -f1-6 out/strict.txt | sort | uniq -c | sort -rn | head -40;;
fixed) for v in head prev base; do b $v att & done; wait; corpus fresh rv/fresh.txt; corpus fixed rv/fixed.txt 90;;
random) for v in head prev base strict; do b $v att & done; wait; for k in reads twiceread writes walwrites twice; do python3 rv/gen.py $k 20000 2500 > out/$k.in; corpus $k out/$k.in 30; done
  cat out/{reads,twiceread,writes,walwrites,twice}.in rv/fixed.txt rv/fresh.txt > out/every.in; STRICT_LOG=$ROOT/out/strict.txt ./att-strict grant c < out/every.in > /dev/null; echo "== reads outside a read"; cut -d'<' -f1-6 out/strict.txt | sort | uniq -c | sort -rn | head -60;;
cost) for v in base head; do b $v shut; b $v cost --release; done; for v in base head; do echo "##### shut $v"; ./shut-$v 2>&1 | cut -c1-260; done
  for i in 1 2 3 4 5; do for v in base head; do ./cost-$v grant | sed "s/^/$v	/" >> out/cost.txt; done; done; ./cost-head c | sed "s/^/C	/" >> out/cost.txt; sed -n "/^python3 - /,/^P$/p" rv/a4.sh > out/cost-table.sh; bash out/cost-table.sh;;
suite*) python3 rv/strict.py "$ROOT"; export STRICT_LOG=$ROOT/out/strict.txt; scripts/spec-groups.sh --shard ${1#suite}/6 sqlite > out/suite.log 2>&1; echo "suite ended $?"; tail -25 out/suite.log; echo "== reads outside a read"; cat out/strict.txt 2>/dev/null | sort | uniq -c | sort -rn | cut -c1-700 | head -80;;
esac; echo FINISHED
