#!/bin/bash
# Runs SQLite's own tests on Grant's engine, compared with C SQLite 3.51.0
# after every statement (issue #371). Exits 1 on a difference that
# scripts/sqlite_engine_public_tests_known.yml does not list.
#
#   scripts/sqlite_engine_public_tests.sh [COMMIT [FILE.test...]]
#
# Tests the engine of this checkout (COMMIT left out or `-`), or src/ of COMMIT
# with this checkout's runner. BATCH names the tests (writes, the default, or
# storage; see fetch_sqlite_public_tests.sh). WORKERS (default 4) files run at once; the report and all scratch
# go under WORK (default tmp/sqlite-public-tests). Install the shards first.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
commit=${1:--}
test $# -gt 0 && shift
mkdir -p "${WORK:=$root/tmp/sqlite-public-tests}"
work=$(cd "$WORK" && pwd)
tree=$root
if test "$commit" != -; then
  commit=$(git -C "$root" rev-parse --verify "$commit^{commit}")
  tree=$work/tree
  rm -rf "$tree"
  mkdir -p "$tree"
  git -C "$root" archive "$commit" src spec/support | tar -x -C "$tree"
  mkdir -p "$tree/scripts"
  cp "$root/spec/support/sqlite_engine/public_tests.cr" "$tree/spec/support/sqlite_engine/"
  cp "$root/scripts/sqlite_engine_public_tests.cr" "$tree/scripts/"
  ln -s "$root/lib" "$tree/lib"
fi
echo "engine: $commit (- is this checkout)"

suite=$("$root/scripts/fetch_sqlite_public_tests.sh" "$work/suite" "${BATCH:-writes}")
library_path=$("$root/scripts/build_reference_sqlite.sh" "$work/reference")
export CRYSTAL_LIBRARY_PATH=$library_path
(cd "$tree" && "${CRYSTAL:-crystal-alpha}" build --release scripts/sqlite_engine_public_tests.cr -o "$work/sqlite_engine_public_tests")
"$work/sqlite_engine_public_tests" run "$suite" "$root/scripts/sqlite_engine_public_tests_known.yml" "${WORKERS:-4}" "$work/report" "$@"
