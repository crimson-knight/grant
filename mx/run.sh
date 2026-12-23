#!/bin/bash
# run.sh SET... : builds the runner on this tree and compares Grant's engine with C 3.51.0 on each set, C and Grant side by side
set -uo pipefail; ulimit -n 65536 2>/dev/null || true; mkdir -p out; PY=$(command -v python3 || command -v python); X=; [ "${OS:-}" = Windows_NT ] && X=.exe
sed -i '/strict_reads/d' spec/support/sqlite_engine/reference_library.cr
ENGINE_ROOT=.. crystal build --no-color mx/att.cr -o att$X 2>&1 | tail -15; [ -x att$X ] || { echo "BUILD FAILED"; exit 1; }
one(){ case $1 in m[0-9]*) $PY mx/gen_places.py "${1#m}" 16;; t[0-9]) $PY mx/gen_twice.py | awk -v k="${1#t}" 'BEGIN{n=-1} /^===/{n++} n%4==k';; *) $PY mx/gen_$1.py;; esac > out/$1.in
  ./att$X c c < out/$1.in > out/$1-c.txt 2> out/$1-c.err & ./att$X grant c < out/$1.in > out/$1-grant.txt 2> out/$1-grant.err & wait; $PY mx/cmp.py $1; }
for s in "$@"; do one $s & done; wait; echo FINISHED
