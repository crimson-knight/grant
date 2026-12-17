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
set -euo pipefail

destination=${1:?usage: scripts/build_reference_sqlite.sh DESTINATION}
name=sqlite-amalgamation-3510000
url=https://www.sqlite.org/2025/$name.zip
sha256=1caf7116f2910600d04473ad69d37ec538fa62fa36adccd37b5e0e43647c98be

mkdir -p "$destination"
zip=$destination/$name.zip
test -f "$zip" || curl --fail --silent --show-error --location --user-agent "Grant-CI/1.0" --output "$zip" "$url"
if command -v sha256sum >/dev/null; then
  actual=$(sha256sum "$zip" | cut -d' ' -f1)
else
  actual=$(shasum -a 256 "$zip" | cut -d' ' -f1)
fi
if test "$actual" != "$sha256"; then
  echo "$name.zip has sha256 $actual, expected $sha256" >&2
  exit 1
fi
echo "$name.zip sha256 $actual (pinned)" >&2

unzip -q -o "$zip" -d "$destination"
source=$destination/$name
(
  cd "$source"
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
