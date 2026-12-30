#!/bin/bash
# Build scripts/sqlite_engine_write_differential.cr with the reference library
# and pass its executable as the first argument.
set -euo pipefail
runner=${1:?pass the write comparison executable}
work=$(mktemp -d "${TMPDIR:-/tmp}/grant-write.XXXXXXXX")
trap 'rm -rf "$work"' EXIT

# A successful empty SELECT, two refusals and a later row all count.
cat > "$work/writes.sql" <<'SQL'
CREATE TABLE t(id INTEGER PRIMARY KEY, v NOT NULL)
SELECT v FROM t
INSERT INTO t VALUES (1, 2)
UPDATE t SET id = 'x'
UPDATE t SET v = NULL
UPDATE t SET v = v + 1
SELECT v FROM t
SQL
"$runner" replay "$work/writes.sql" 3791229 "$work/replay"
summary="$work/replay/summary.txt"
grep -Fx 'C errors: 2' "$summary"
grep -Fx 'row comparisons after a failed statement: 2' "$summary"
grep -Fx 'statements matching C: 7' "$summary"
grep -Fx 'rows compared: 1' "$summary"
grep -Fx 'differences: 0' "$summary"

"$runner" random 3791229 1 1 "$work/one"
grep -Fx 'sequences: 1' "$work/one/summary.txt"
grep -Fx 'differences: 0' "$work/one/summary.txt"

# Refuse an incomplete comparison both when a worker cannot open its
# workspace and when its output goes to a sink instead of a report file.
for fault in failed missing; do
  dir="$work/$fault"
  mkdir "$dir"
  if [[ "$fault" == failed ]]; then
    touch "$dir/work"
  else
    ln -s /dev/null "$dir/worker-0.txt"
  fi
  code=0
  "$runner" random 3791229 1 1 "$dir" > "$dir/log" 2>&1 || code=$?
  [[ $code == 1 ]]
  grep -Fx 'random comparison incomplete: worker failed or missing report' "$dir/log"
  grep -Fx 'workers failed: 1' "$dir/summary.txt"
done
