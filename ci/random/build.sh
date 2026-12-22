#!/bin/bash
# Builds the deciding program against pinned C (gp), against patched C (gr) and
# its specs (gs). Run it with the tested commit in work/grant.
set -euo pipefail
tools=$(cd "$(dirname "$0")" && pwd)
work=$PWD/work
mkdir -p "$work/bin"
cp -R "$tools/gate" "$work/gate"
export CRYSTAL=crystal
pinned=$("$tools/build_reference_sqlite.sh" "$work/pinned")
patched=$("$tools/build_reference_sqlite.sh" "$work/patched" --recheck-rule)
cd "$work/grant"
CRYSTAL_LIBRARY_PATH=$pinned crystal build --release --error-on-warnings ../gate/gate.cr -o ../bin/gp &
first=$!
CRYSTAL_CACHE_DIR=$work/cache-patched CRYSTAL_LIBRARY_PATH=$patched crystal build --release --error-on-warnings ../gate/gate.cr -o ../bin/gr
wait "$first"
CRYSTAL_LIBRARY_PATH=$pinned crystal build --error-on-warnings ../gate/gate_spec.cr -o ../bin/gs
GATE=$work/bin/gp PATCHED=$work/bin/gr "$work/bin/gs" --no-color
