#!/bin/bash
# Fetches SQLite 3.51.0's own tests (public domain), pinned by hash, and
# extracts the SQL that scripts/sqlite_engine_public_tests.cr runs. Prints the
# path of the extracted suite.
#
#   scripts/fetch_sqlite_public_tests.sh DESTINATION
#
# Two hashes are checked: the source archive's, and the extracted suite's, so
# a Tcl that reads the tests in another way fails here. After a deliberate
# change of the extraction, write the new hash below.
set -euo pipefail

destination=${1:?usage: scripts/fetch_sqlite_public_tests.sh DESTINATION}
scripts=$(cd "$(dirname "$0")" && pwd)
name=sqlite-src-3510000
url=https://www.sqlite.org/2025/$name.zip
archive_sha256=5330719b8b80bf563991ff7a373052943f5357aae76cd1f3367eab845d3a75b7
suite_sha256=d4e408c54ef0af92cb75a42989a782088e03c8ea922fd96900ac596c1f4b947d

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

mkdir -p "$destination"
zip=$destination/$name.zip
test -f "$zip" || curl --fail --silent --show-error --location --user-agent "Grant-CI/1.0" --output "$zip" "$url"
check "$zip" "$archive_sha256"
rm -rf "${destination:?}/$name"
unzip -q "$zip" "$name/test/*.test" -d "$destination"

# trans*.test takes transitive1.test too, whose WHERE clauses cost little to run.
files=$(cd "$destination/$name/test" && LC_ALL=C ls insert*.test conflict*.test fkey*.test e_fkey.test trigger*.test \
  update*.test upsert*.test delete*.test trans*.test savepoint*.test)
suite=$destination/sqlite-3510000-public-tests.jsonl
# shellcheck disable=SC2086 # one argument for each file
"${TCLSH:-tclsh}" "$scripts/sqlite_engine_public_tests_extract.tcl" "$destination/$name/test" "$suite" $files
check "$suite" "$suite_sha256"
echo "$suite"
