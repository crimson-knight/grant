#!/bin/bash
# Runs the gate with planted faults. run.sh PART, in the folder that holds bin/ and gate/known_faults.txt.
set -uo pipefail; ulimit -n 65536; W=$PWD; O=$W/result; mkdir -p "$O"
printf '#!/bin/bash\nunset MUTANT\nexec %s/bin/go "$@"\n' "$W" > bin/go-clean; chmod +x bin/*
one(){ local t f=$O/$1-$3-$4.txt c=0; t=$(date +%s); RELEASED=$2 bin/gp "$5" "$4" bin/gr "$3" > "$f" 2>&1 || c=$?
 echo "$1 $3 $4 exit $c, $(($(date +%s)-t)) s | $(grep -m1 '^seed' "$f") | $(grep -m1 '^result' "$f" | cut -d, -f2-)"; }
check(){ one $1 $2 orphans 4750000 300 & one $1 $2 differences 4740000 400 & one $1 $2 actions 4731000 600 & wait
 one $1 $2 rebuild 4760000 300 & one $1 $2 cascades 110000 300 & one $1 $2 mixed 352202612 300 & wait; }
seeds(){ grep '^#[0-9]' gate/known_faults.txt | while read -r _ kind seed _; do seed=${seed%:}; echo "@@ $1 $kind $seed"; RELEASED=$W/bin/go-clean bin/gp 1 "$seed" bin/gr "$kind" < /dev/null 2>&1; done > "$O/listed-$1.txt"; echo "listed seeds $1 done"; }
clean(){ export TMPDIR=/dev/shm; for m in "$@"; do echo "##### planted $m $(date +%T)"; export MUTANT=$m; check $m "$W/bin/go-clean"; done; }
released(){ for m in "$@"; do echo "##### planted in the last release too: $m $(date +%T)"; export MUTANT=$m; check $m-rel "$W/bin/go"; done; unset MUTANT; }
case $1 in
 A) clean k1 k2 o1 o2 o3; released k1 k2 o1 o2 o3 ;;
 B) clean o4 o5 v1 v2 w1; released o4 o5 v1 v2 ;;
 C) clean d1 d2 e1 r1 c1; released d1 e1 r1 ;;
 D) echo "##### baseline $(date +%T)"; check none "$W/bin/go-clean"; check again "$W/bin/go-clean"
    for f in "$O"/none-*; do cmp "$f" "${f/none-/again-}" && echo "repeatable $(basename "$f")"; done
    echo "== no last release"; bin/gp 5 4731000 bin/gr actions; echo "exit $?"
    echo "== a C SQLite of another version"; RELEASED=bin/go-clean bin/gn 5 4731000 bin/gr actions; echo "exit $?"
    export TMPDIR=/dev/shm; seeds none & NOLIST=1 seeds nolist & wait
    for m in k2 o1 o3 o5 v1 w1 d1; do MUTANT=$m seeds $m & MUTANT=$m NOLIST=1 seeds $m-nolist & wait; done ;;
esac
echo "finished $(date +%T)"
