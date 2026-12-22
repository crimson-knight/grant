#!/bin/bash
# Builds the deciding program against pinned C (gp), against patched C (gr) and
# its specs (gs), and the last release's judge (go). Run it with the tested
# commit in work/grant and the last release in work/released.
set -euo pipefail
tools=$(cd "$(dirname "$0")" && pwd)
work=$PWD/work
mkdir -p "$work/bin"
cp -R "$tools/gate" "$work/gate"
export CRYSTAL=crystal
pinned=$("$tools/../../scripts/build_reference_sqlite.sh" "$work/pinned")
patched=$("$tools/../../scripts/build_reference_sqlite.sh" "$work/patched" --recheck-rule)
cd "$work/grant"
CRYSTAL_LIBRARY_PATH=$pinned crystal build --release --error-on-warnings ../gate/gate.cr -o ../bin/gp &
first=$!
CRYSTAL_CACHE_DIR=$work/cache-patched CRYSTAL_LIBRARY_PATH=$patched crystal build --release --error-on-warnings ../gate/gate.cr -o ../bin/gr
wait "$first"
CRYSTAL_LIBRARY_PATH=$pinned crystal build --error-on-warnings ../gate/gate_spec.cr -o ../bin/gs
# The last release's engine, for the rows without a parent it refused.
mkdir -p "$work/release/gate"
cp "$tools/gate/released.cr" "$work/release/gate/"
mv "$work/released" "$work/release/released"
(cd "$work/release/released" && CRYSTAL_LIBRARY_PATH=$pinned crystal build --release ../gate/released.cr -o "$work/bin/go")
RELEASED=$work/bin/go GATE=$work/bin/gp PATCHED=$work/bin/gr "$work/bin/gs" --no-color || echo "SELF-TESTS FAILED"
