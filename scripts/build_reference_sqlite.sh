#!/bin/bash
# Builds C SQLite 3.51.0, the library Grant's engine is checked against
# (spec/support/sqlite_engine/reference_library.cr), on macOS and Linux from
# the amalgamation pinned by hash: the same zip scripts/windows/build_sqlite.ps1
# builds on Windows, compiled with the amalgamation's own defaults. Writes
# libsqlite3.a and the sqlite3 shell to DESTINATION and prints the
# CRYSTAL_LIBRARY_PATH that links a spec against it ahead of the system's.
# CRYSTAL names the compiler whose library path follows it (crystal-alpha
# unless set):
#
#   export CRYSTAL_LIBRARY_PATH=$(scripts/build_reference_sqlite.sh /tmp/sqlite-3510000)
#   crystal-alpha spec spec/grant/sqlite_engine/query/select_spec.cr
#
# With --recheck-rule after DESTINATION it builds "patched C" instead: the same
# source with ci/random/sqlite_recheck_rule.patch, whose recheck after a REPLACE
# follows #382's rule. Only the random sets (ci/random) use it, and it needs a
# DESTINATION of its own. The source is checked before the patch goes in and after.
set -euo pipefail

usage="usage: scripts/build_reference_sqlite.sh DESTINATION [--recheck-rule]"
destination=${1:?$usage}
option=${2:-}
if test -n "$option" && test "$option" != --recheck-rule; then
  echo "$usage" >&2
  exit 2
fi
patch_file=$(cd "$(dirname "$0")/../ci/random" && pwd)/sqlite_recheck_rule.patch
name=sqlite-amalgamation-3510000
url=https://www.sqlite.org/2025/$name.zip
sha256=1caf7116f2910600d04473ad69d37ec538fa62fa36adccd37b5e0e43647c98be

mkdir -p "$destination"
zip=$destination/$name.zip
test -f "$zip" || curl --fail --silent --show-error --location --user-agent "Grant-CI/1.0" --output "$zip" "$url"
check() {
  local actual
  if command -v sha256sum >/dev/null; then
    actual=$(sha256sum "$1" | cut -d' ' -f1)
  else
    actual=$(shasum -a 256 "$1" | cut -d' ' -f1)
  fi
  if test "$actual" != "$2"; then
    echo "$(basename "$1") has sha256 $actual, expected $2" >&2
    exit 1
  fi
  echo "$(basename "$1") sha256 $actual (pinned)" >&2
}
check "$zip" "$sha256"

unzip -q -o "$zip" -d "$destination"
source=$destination/$name
(
  cd "$source"
  if test "$option" = --recheck-rule; then
    check sqlite3.c dc58f0b5b74e8416cc29b49163a00d6b8bf08a24dd4127652beaaae307bd1839
    check "$patch_file" 81f62d5d6caa2fc5d03866011bf6285eaa69b49f3729e0c9e26492f471262704
    patch -p1 <"$patch_file" >&2
    check sqlite3.c f880afbde4dee816299aa8299278dbeac4d9817bfc16b54982fd9ebdb2ef8fd4
  fi
  cc -O2 -c sqlite3.c -o sqlite3.o
  ar rcs libsqlite3.a sqlite3.o
  if test "$(uname)" = Linux; then
    cc -O2 shell.c sqlite3.o -o sqlite3 -lpthread -ldl -lm
  else
    cc -O2 shell.c sqlite3.o -o sqlite3
  fi
  rm sqlite3.o
)
"$source/sqlite3" -version >&2

library_path=$("${CRYSTAL:-crystal-alpha}" env CRYSTAL_LIBRARY_PATH)
echo "$source${library_path:+:$library_path}"
