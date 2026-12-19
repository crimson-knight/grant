#!/usr/bin/env bash
# Tests the temp-folder check of scripts/spec-groups.sh with a stand-in
# compiler, in scratch copies of the scripts folder: a group that leaves
# nothing passes; a group that leaves a folder or a file fails and names it;
# each group starts in its own empty temp folder; a spec failure with nothing
# left still shows the log; and the script leaves nothing in the temp folder
# it was given. CI runs it in the formatting job.
#
#   scripts/spec-groups_test.sh
set -euo pipefail

scripts_folder="$(cd "$(dirname "$0")" && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
passed=0 failed=0

# Makes a fresh folder holding spec-groups.sh, a stand-in compiler, and one
# spec directory per argument (spec/<name>/a_spec.cr), and prints its path.
# The stand-in reads the spec file: a line "leave-folder NAME" or
# "leave-file NAME" makes that entry in $TMPDIR, "fail" exits 1, and
# "expect-empty" exits 1 unless $TMPDIR starts empty.
folder_with() {
  local folder name
  folder="$(mktemp -d "$scratch/case.XXXXXX")"
  mkdir -p "$folder/scripts" "$folder/bin" "$folder/temp"
  cp "$scripts_folder/spec-groups.sh" "$folder/scripts/"
  cat > "$folder/bin/crystal" <<'STAND_IN'
#!/usr/bin/env bash
set -eu
[ "$1" = spec ] || exit 2
shift
status=0
for file in "$@"; do
  case "$file" in -*) continue ;; esac
  while read -r word name; do
    case "$word" in
      expect-empty) [ -z "$(ls -A "$TMPDIR")" ] || { echo "temp folder was not empty"; status=1; } ;;
      leave-folder) mkdir -p "$TMPDIR/$name" && : > "$TMPDIR/$name/data.db" ;;
      leave-file) : > "$TMPDIR/$name" ;;
      fail) echo "stand-in spec failed"; status=1 ;;
    esac
  done < "$file"
done
if [ "$status" -eq 0 ]; then echo "1 examples, 0 failures, 0 errors, 0 pending"; else echo "1 examples, 1 failures, 0 errors, 0 pending"; fi
exit "$status"
STAND_IN
  chmod +x "$folder/bin/crystal"
  for name in "$@"; do
    mkdir -p "$folder/spec/${name%%=*}"
    printf '%s\n' "${name#*=}" | tr ';' '\n' > "$folder/spec/${name%%=*}/a_spec.cr"
  done
  echo "$folder"
}

# expect NAME STATUS PATTERN... -- SPEC...: runs the script on the specs and
# checks its exit status, that every PATTERN (extended regex) is in its output,
# and that its temp folder is empty afterward.
expect() {
  local name="$1" wanted_status="$2"
  shift 2
  local list_of_patterns=()
  while [ "$1" != -- ]; do list_of_patterns+=("$1"); shift; done
  shift
  local folder status=0 output problem="" pattern
  folder="$(folder_with "$@")"
  output="$(cd "$folder" && TMPDIR="$folder/temp" CRYSTAL="$folder/bin/crystal" SPEC_GROUP_INCREMENTAL=0 \
    SPEC_GROUP_LINK_FLAGS="" scripts/spec-groups.sh sqlite 2>&1)" || status=$?
  [ "$status" = "$wanted_status" ] || problem="exit $status, wanted $wanted_status"
  for pattern in ${list_of_patterns[@]+"${list_of_patterns[@]}"}; do
    printf '%s\n' "$output" | grep -Eq -- "$pattern" || problem="$problem; no line matches /$pattern/"
  done
  [ -z "$(ls -A "$folder/temp")" ] || problem="$problem; the script left $(ls -A "$folder/temp") in its temp folder"
  if [ -z "$problem" ]; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    printf 'spec-groups_test failed: %s: %s\n--- output\n%s\n' "$name" "$problem" "$output" >&2
  fi
}

expect "a group that leaves nothing passes" 0 "All 1 groups passed" -- \
  "clean=expect-empty"
expect "a group that leaves a folder fails and names it" 1 \
  "left 1 in the temp folder" "^      grant-sqlite-engine-123-random-0$" "^  sqlite spec/leaky$" -- \
  "leaky=leave-folder grant-sqlite-engine-123-random-0"
expect "a single leftover file counts" 1 "left 1 in the temp folder" "^      busy.db$" -- \
  "leaky=leave-file busy.db"
expect "every entry is counted" 1 "left 2 in the temp folder" -- \
  "leaky=leave-folder one;leave-file two"
expect "the next group starts in an empty temp folder" 1 \
  "spec/a_leaky .*left 1 in the temp folder" "spec/b_clean +1 examples, 0 failures" -- \
  "a_leaky=leave-folder scratch" "b_clean=expect-empty"
expect "a spec failure with nothing left still shows the log" 1 "stand-in spec failed" -- \
  "broken=fail"

echo "spec-groups_test: $passed passed, $failed failed"
[ "$failed" -eq 0 ]
