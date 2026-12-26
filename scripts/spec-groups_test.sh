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
# "expect-empty" exits 1 unless $TMPDIR starts empty, "alone" exits 1 when
# another group's temp folder is still beside it, and "linger" waits 5 s.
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
      alone) [ "$(ls -A "$TMPDIR/.." | wc -l | tr -d ' ')" = 1 ] || { echo "another group's temp folder is still there"; status=1; } ;;
      linger) sleep 5 ;;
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
# checks its exit status, that every PATTERN (extended regex) is in its output
# (a PATTERN starting with ! must match no line), and that its temp folder is
# empty afterward. VAR=VALUE words before the patterns set the environment.
expect() {
  local name="$1" wanted_status="$2"
  shift 2
  local list_of_settings=() list_of_patterns=()
  while [[ "$1" =~ ^[A-Z_]+= ]]; do list_of_settings+=("$1"); shift; done
  while [ "$1" != -- ]; do list_of_patterns+=("$1"); shift; done
  shift
  local folder status=0 output problem="" pattern
  folder="$(folder_with "$@")"
  output="$(cd "$folder" && env TMPDIR="$folder/temp" CRYSTAL="$folder/bin/crystal" SPEC_GROUP_INCREMENTAL=0 \
    SPEC_GROUP_LINK_FLAGS="" ${list_of_settings[@]+"${list_of_settings[@]}"} scripts/spec-groups.sh sqlite 2>&1)" || status=$?
  [ "$status" = "$wanted_status" ] || problem="exit $status, wanted $wanted_status"
  for pattern in ${list_of_patterns[@]+"${list_of_patterns[@]}"}; do
    if [ "${pattern:0:1}" = "!" ]; then
      ! printf '%s\n' "$output" | grep -Eq -- "${pattern:1}" || problem="$problem; a line matches /${pattern:1}/"
    else
      printf '%s\n' "$output" | grep -Eq -- "$pattern" || problem="$problem; no line matches /$pattern/"
    fi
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
  "a_leaky=leave-folder scratch" "b_clean=expect-empty;alone"
expect "the list stops at SPEC_GROUP_LEFTOVER_LINES and the count stays exact" 1 SPEC_GROUP_LEFTOVER_LINES=1 \
  "left 2 in the temp folder" "^      one$" "!^      two$" -- \
  "leaky=leave-file one;leave-file two"
expect "the list holds exactly SPEC_GROUP_LEFTOVER_LINES entries" 1 SPEC_GROUP_LEFTOVER_LINES=2 \
  "left 2 in the temp folder" "^      one$" "^      two$" -- \
  "leaky=leave-file one;leave-file two"
expect "a group killed over the memory limit is not charged for what it left" 1 SPEC_GROUP_MAX_RSS_GB=0 \
  "killed: over 0 GB" "!in the temp folder" -- \
  "heavy=leave-file partial.db;linger"
expect "a spec failure with nothing left still shows the log" 1 "stand-in spec failed" -- \
  "broken=fail"

# Four ordered files exercise the exact association boundary. Run the
# production selector with the same weight and number of shares as CI.
(
  cd "$(folder_with grant/associations= neighbor=)"
  export CRYSTAL="$PWD/bin/crystal" TMPDIR="$PWD/temp" SPEC_GROUP_INCREMENTAL=0 SPEC_GROUP_LINK_FLAGS=""
  dir=spec/grant/associations
  export SPEC_GROUP_DIR_MAX_FILES="$dir=3" SPEC_GROUP_WEIGHTS="$dir=3"
  files() { scripts/spec-groups.sh --list-files --only "$dir" "$@"; }
  check() { if [ "$1" != "$2" ]; then printf '%s\nexpected: %s\nreceived: %s\n' "$3" "$2" "$1" >&2; exit 1; fi; }
  first="$dir/a_spec.cr $dir/b_spec.cr"
  second="$dir/c_spec.cr $dir/d_spec.cr"
  touch "$dir/b_spec.cr"
  check "$(files)" "$first" "two files"
  touch "$dir/c_spec.cr"
  check "$(files)" "$first $dir/c_spec.cr" "three files"
  touch "$dir/d_spec.cr"
  check "$(files)" "$first $dir/c_spec.cr
$dir/d_spec.cr" "file four starts a new group"
  touch spec/neighbor/{b,c,d}_spec.cr
  neighbor="spec/neighbor/a_spec.cr spec/neighbor/b_spec.cr spec/neighbor/c_spec.cr spec/neighbor/d_spec.cr"
  check "$(scripts/spec-groups.sh --list-files --only spec/neighbor)" "$neighbor" "other directory"
  # Four ordinary files weigh less than three association files but more
  # than one. Dropping the association weight swaps the two shares.
  check "$(files --only spec/neighbor --shard 1/2)" "$first $dir/c_spec.cr" "heaviest first"
  check "$(unset SPEC_GROUP_WEIGHTS; files --only spec/neighbor --shard 2/2)" "$neighbor
$dir/d_spec.cr" "weight three by default"
  touch "$dir"/{e,f,g}_spec.cr
  all_six="$first $second $dir/e_spec.cr $dir/f_spec.cr"
  check "$(unset SPEC_GROUP_DIR_MAX_FILES; files)" "$all_six
$dir/g_spec.cr" "default at file seven"
  touch "$dir"/{h,i,j,k,l,m,n,o,p,q,r,s}_spec.cr
  for share in 1 2 3 4 5 6; do files --shard "$share/6"; done > shares
  ls "$dir"/*_spec.cr > expected
  tr ' ' '\n' < shares | sort > found
  cmp expected found
  check "$(wc -l < shares | tr -d ' ')" 7 "six triples and one singleton"
  check "$(files --shard 1/6)" "$first $dir/c_spec.cr
$dir/s_spec.cr" "last partial group goes to the first tied share"
  echo "PASS association limit, default, neighbor, weighted shares and exact file membership"
)
passed=$((passed + 1))

# Use a synthetic first process-tree reading in KiB. Only the first
# reading is nonzero. A real memory split drives the saved program names
# and replay order, using the repository's program builder and checksums.
(
  fixture="$(folder_with grant/associations=)"
  cp "$scripts_folder/ci_spec_program.rb" "$fixture/scripts/"
  cd "$fixture"
  export PATH="$PWD/bin:$PATH" TMPDIR="$PWD/temp" CRYSTAL="$PWD/bin/compiler"
  export SPEC_GROUP_INCREMENTAL=0 SPEC_GROUP_LINK_FLAGS="" SPEC_GROUP_MAX_RSS_GB=1
  export SPEC_GROUP_DIR_MAX_FILES=spec/grant/associations=4
  dir=spec/grant/associations
  touch "$dir"/{b,c,d}_spec.cr
  cat > bin/ps <<'PS'
#!/bin/bash
if [ "$1 $2 $3" = "-o rss= -p" ]; then
  if [ -e first-kib ]; then mv first-kib read-kib; cat read-kib; else echo 0; fi
else
  exec /bin/ps "$@"
fi
PS
  cat > bin/compiler <<'COMPILER'
#!/bin/bash
set -eu
[ "$1" = build ] && [ "$2" = -o ] || exit 10
# Record only the short fixture names, in the order compiled.
files=$(sed -n 's|^require "\./spec/grant/associations/\([a-z]\)_spec.cr"$|\1|p' "$4" | tr -d '\n')
case "$files" in
  abcd)
    [ ! -f "$SPEC_GROUP_PROGRAM_DIR/split-spec_grant_associations" ] || exit 11
    # Keep the oversized parent alive for the first reading even on a fast host.
    if [ "$SPEC_GROUP_PROGRAM_DIR" = "$PWD/over" ]; then exec sleep 5; fi ;;
  ab|cd) [ -f "$SPEC_GROUP_PROGRAM_DIR/split-spec_grant_associations" ] || exit 12 ;;
  *) exit 13 ;;
esac
echo "$files" >> builds
echo "$3" > "program-$files"
printf '%s\n' '#!/bin/bash' "echo '$files' >> runs" 'echo "1 examples, 0 failures, 0 errors, 0 pending"' > "$3"
chmod +x "$3"
COMPILER
  chmod +x bin/ps bin/compiler
  try() {
    : > read-kib
    echo "$1" > first-kib
    : > builds
    : > runs
    SPEC_GROUP_PROGRAM="$2" scripts/spec-groups.sh --only "$dir" sqlite > result 2>&1 || {
      cat result >&2
      return 1
    }
    [ "$(cat read-kib)" = "$1" ]
  }
  export SPEC_GROUP_PROGRAM_DIR="$PWD/within"
  try 1048576 save
  [ "$(cat runs)" = abcd ] && [ "$(cat builds)" = abcd ] || exit 20
  [ ! -e within/split-spec_grant_associations ]
  try 1048576 reuse
  [ ! -s builds ] && [ "$(cat runs)" = abcd ] || exit 21
  export SPEC_GROUP_PROGRAM_DIR="$PWD/over"
  [ ! -e over/split-spec_grant_associations ]
  try 1048577 save
  grep -Fq 'over the limit: splitting in two' result
  [ -f over/split-spec_grant_associations ]
  halves=$(printf 'ab\ncd')
  [ "$(cat builds)" = "$halves" ] && [ "$(cat runs)" = "$halves" ] || exit 23
  try 1048576 reuse
  grep -Fq 'using recorded split' result
  [ ! -s builds ] && [ "$(cat runs)" = "$halves" ] || exit 22
  # Remove one program at a time. The intact sibling still runs once.
  missing() {
    local program status=0
    program="$(cat "program-$1")"
    mv "$program" "$program.saved"
    : > runs
    SPEC_GROUP_PROGRAM=reuse scripts/spec-groups.sh --only "$dir" sqlite > result 2>&1 || status=$?
    if [ "$status" -ne 1 ] || ! grep -Fxq '    missing or changed spec program' result ||
       [ "$(tail -1 result)" != "  sqlite $dir.$3" ] || [ -s builds ] || [ "$(cat runs)" != "$2" ]; then
      echo "Unexpected replay with $1 missing, exit $status" >&2
      cat result >&2
      exit 24
    fi
    mv "$program.saved" "$program"
  }
  missing ab cd a
  missing cd ab b
  try 1048576 reuse
  [ ! -s builds ] && [ "$(cat runs)" = "$halves" ] || exit 25
  mkdir -p spec/single
  touch spec/single/a_spec.cr over/split-spec_single
  status=0
  SPEC_GROUP_PROGRAM=reuse scripts/spec-groups.sh --only spec/single sqlite > result 2>&1 || status=$?
  if [ "$status" -ne 2 ] || ! grep -Fxq 'invalid recorded split: spec/single' result ||
     [ -s builds ] || [ "$(cat runs)" != "$halves" ]; then
    echo "Unexpected replay of a single file with a split, exit $status" >&2
    cat result >&2
    exit 26
  fi
  echo "PASS memory boundary, ordered split, replay, missing child and one-file refusal"
)
passed=$((passed + 1))

echo "spec-groups_test: $passed passed, $failed failed"
[ "$failed" -eq 0 ]
