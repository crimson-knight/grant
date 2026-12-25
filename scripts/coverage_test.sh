#!/usr/bin/env bash
# Tests scripts/coverage.sh at its edges with stand-ins for kcov and for
# `crystal build` (the report itself runs on the real compiler): one group and
# several, blank group lines, a failing or empty groups command, a missing,
# met or missed floor, a second floor (COVERAGE_PART), a failing spec, and a
# measurement in shares (COVERAGE_SHARE_ONLY) with its merge
# (COVERAGE_MERGE_SHARES), also with a share that is missing, empty, damaged,
# repeated, failed or canceled. The Coverage workflow runs it.
#
#   scripts/coverage_test.sh
set -euo pipefail

real_crystal="$(command -v "${CRYSTAL:-crystal}")"
repository="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$scratch"' EXIT

mkdir -p "$scratch/bin"
# `crystal build ... -o BINARY ...` makes an empty BINARY; every other command
# goes to the real compiler.
cat > "$scratch/bin/crystal" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = build ]; then
  echo "build $*" >> "$STUB_LOG"
  for argument in "$@"; do
    case "$argument" in *.cr) sed 's/^/entry: /' "$argument" >> "$STUB_LOG" ;; esac
  done
  while [ "$#" -gt 0 ]; do
    if [ "$1" = -o ]; then : > "$2"; exit 0; fi
    shift
  done
  exit 1
fi
exec "$REAL_CRYSTAL" "$@"
STUB
# kcov OPTIONS OUT BINARY ... writes OUT/<binary name>/coverage.json from
# STUB_GROUP_JSON_<n> (n from the binary name) and a metadata file beside it,
# and exits STUB_KCOV_STATUS_<n>; with STUB_KCOV_WRITES_NOTHING it only exits;
# kcov --merge OUT DIR... writes OUT/kcov-merged/coverage.json from
# STUB_MERGED_JSON.
cat > "$scratch/bin/kcov" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = --merge ]; then
  mkdir -p "$2/kcov-merged"
  printf '%s' "$STUB_MERGED_JSON" > "$2/kcov-merged/coverage.json"
  echo "merge $*" >> "$STUB_LOG"
  exit 0
fi
echo "include $1" >> "$STUB_LOG"
shift
out="$1" binary="$2"
name="$(basename "$binary")"
number="${name#specs-}"
[ -z "${STUB_KCOV_WRITES_NOTHING:-}" ] || exit 0
mkdir -p "$out/$name/metadata"
echo "lines of $name" > "$out/$name/metadata/0a1b2c3d"
json_variable="STUB_GROUP_JSON_$number"
status_variable="STUB_KCOV_STATUS_$number"
printf '%s' "${!json_variable}" > "$out/$name/coverage.json"
echo "kcov $name" >> "$STUB_LOG"
exit "${!status_variable:-0}"
STUB
chmod +x "$scratch/bin/crystal" "$scratch/bin/kcov"

project="$scratch/project"
mkdir -p "$project/scripts" "$project/spec/a" "$project/src"
cp "$repository/scripts/coverage.sh" "$repository/scripts/coverage_report.cr" "$project/scripts/"
: > "$project/spec/a/one_spec.cr"
: > "$project/spec/two_spec.cr"

export REAL_CRYSTAL="$real_crystal" STUB_LOG="$scratch/log"
# A cache of its own, so test runs on a shared machine never race on the
# compiled `crystal run` program.
export CRYSTAL_CACHE_DIR="$scratch/crystal-cache"
export PATH="$scratch/bin:$PATH"
unset CRYSTAL GITHUB_STEP_SUMMARY

json_for() { # FILE COVERED TOTAL
  printf '{"files": [{"file": "%s/src/%s", "covered_lines": "%s", "total_lines": "%s"}]}' "$project" "$1" "$2" "$3"
}

list_of_failures=()
passes=0
# expect NAME STATUS ENV... [-- SPEC_FILE...] : runs coverage.sh in the project
# with ENV (and SPEC_FILE arguments) and checks its exit status; the output
# stays in $scratch/out.
expect() {
  local name="$1" wanted="$2"
  shift 2
  : > "$STUB_LOG"
  local status=0
  local list_of_settings=() list_of_arguments=()
  while [ "$#" -gt 0 ]; do
    if [ "$1" = -- ]; then shift; list_of_arguments=("$@"); break; fi
    list_of_settings+=("$1"); shift
  done
  (cd "$project" && env ${list_of_settings[@]+"${list_of_settings[@]}"} scripts/coverage.sh ${list_of_arguments[@]+"${list_of_arguments[@]}"} > "$scratch/out" 2>&1) || status=$?
  if [ "$status" = "$wanted" ]; then
    passes=$((passes + 1))
  else
    list_of_failures+=("$name: exit $status, wanted $wanted")
    sed 's/^/    /' "$scratch/out" >&2
  fi
}
expect_no_build() { # NAME
  if [ -s "$STUB_LOG" ]; then list_of_failures+=("$1: something was built or measured"); else passes=$((passes + 1)); fi
}
expect_output() { # NAME TEXT
  if grep -qF -- "$2" "$scratch/out" "$STUB_LOG"; then passes=$((passes + 1)); else list_of_failures+=("$1: no \"$2\" in the output"); fi
}

echo "54.3" > "$project/.coverage-floor"
half="$(json_for x.cr 543 1000)"

expect "one group at the floor passes" 0 "STUB_GROUP_JSON_1=$half"
expect "an empty GITHUB_STEP_SUMMARY is ignored" 0 "STUB_GROUP_JSON_1=$half" GITHUB_STEP_SUMMARY=
: > "$scratch/summary"
expect "a run with a job summary passes" 0 "STUB_GROUP_JSON_1=$half" "GITHUB_STEP_SUMMARY=$scratch/summary"
if [ "$(grep -c '^## Line coverage' "$scratch/summary")" = 1 ]; then passes=$((passes + 1)); else list_of_failures+=("the job summary holds exactly one report (the self-test writes none)"); fi
expect_output "one group builds every spec file in one program" "(2 spec files)"
expect_output "one group reads its own report" "543 of 1000 lines"
expect_output "the build gets one entry file that requires each spec from the output folder, in order" "entry: require \"../spec/a/one_spec.cr\""
if grep -n '^entry: ' "$STUB_LOG" | tail -1 | grep -qF "require \"../spec/two_spec.cr\""; then passes=$((passes + 1)); else list_of_failures+=("the entry file requires spec/two_spec.cr last"); fi
if grep '^build ' "$STUB_LOG" | grep -q '_spec\.cr'; then list_of_failures+=("no spec file is passed to the build as an argument"); else passes=$((passes + 1)); fi

expect_output "kcov counts the canonical src folder" "include --include-path=$project/src"
ln -s "$project" "$scratch/project-link"
: > "$STUB_LOG"
if (cd "$scratch/project-link" && env "STUB_GROUP_JSON_1=$half" scripts/coverage.sh > "$scratch/out" 2>&1) \
  && grep -qxF "include --include-path=$project/src" "$STUB_LOG"; then
  passes=$((passes + 1))
else
  list_of_failures+=("a checkout reached through a symlink counts its canonical src folder")
fi
rm "$scratch/project-link"
expect "an empty spec file argument fails" 64 "STUB_GROUP_JSON_1=$half" -- ""
expect_output "an empty spec file argument fails: the refusal names its reason" "coverage: no spec files to measure"
expect_no_build "an empty spec file argument builds nothing"
expect "named spec files are the only ones measured" 0 "STUB_GROUP_JSON_1=$half" -- spec/two_spec.cr
expect_output "a named spec file is required" "entry: require \"../spec/two_spec.cr\""
if grep -qF "one_spec.cr" "$STUB_LOG"; then list_of_failures+=("an unnamed spec file stays out"); else passes=$((passes + 1)); fi
mkdir -p "$project/coverage" && echo keep > "$project/coverage/earlier-output"
expect "a named spec file that does not exist fails" 64 "STUB_GROUP_JSON_1=$half" -- spec/none_spec.cr
expect_output "a named spec file that does not exist fails: the refusal names its reason" "coverage: no spec file spec/none_spec.cr"
if [ -f "$project/coverage/earlier-output" ]; then passes=$((passes + 1)); else list_of_failures+=("a refused spec file leaves the earlier output alone"); fi
expect "a named spec file written ./spec/... is accepted" 0 "STUB_GROUP_JSON_1=$half" -- ./spec/two_spec.cr
expect "a named spec file outside this folder is refused" 64 "STUB_GROUP_JSON_1=$half" -- "$project/spec/two_spec.cr"
expect_output "a named spec file outside this folder is refused: the refusal names its reason" "coverage: refused spec file"
expect "COVERAGE_BUILD_FLAGS reach the build" 0 "STUB_GROUP_JSON_1=$half" "COVERAGE_BUILD_FLAGS=-Dalpha --link-flags=-s"
expect_output "both build flags are passed" "build build --debug -Dalpha --link-flags=-s -o"
expect "a missing compiler fails before any build" 64 "STUB_GROUP_JSON_1=$half" CRYSTAL=no-such-crystal
expect_output "a missing compiler fails before any build: the refusal names its reason" "coverage: no-such-crystal is not on PATH"
expect_no_build "a missing compiler builds nothing"

echo "54.4" > "$project/.coverage-floor"
expect "one tenth below the floor fails" 1 "STUB_GROUP_JSON_1=$half"
expect_output "one tenth below the floor names the floor it missed" "is below the floor of 54.4%"
echo "54.3" > "$project/.coverage-floor"

rm "$project/.coverage-floor"
expect "a missing floor file fails before any build" 64 "STUB_GROUP_JSON_1=$half"
expect_output "a missing floor file fails before any build: the refusal names its reason" "coverage: no floor file .coverage-floor"
expect_no_build "a missing floor file builds nothing"
expect "a missing floor file is allowed for the first measurement" 0 "STUB_GROUP_JSON_1=$half" COVERAGE_ALLOW_MISSING_FLOOR=1
echo "54.3" > "$project/.coverage-floor"

printf '#!/usr/bin/env bash\necho\necho spec/a/one_spec.cr\necho "  "\necho spec/two_spec.cr\n' > "$project/scripts/groups"
chmod +x "$project/scripts/groups"
expect "two groups after blank lines are merged" 0 COVERAGE_GROUPS_COMMAND=scripts/groups \
  "STUB_GROUP_JSON_1=$(json_for x.cr 1 1000)" "STUB_GROUP_JSON_2=$(json_for x.cr 2 1000)" "STUB_MERGED_JSON=$half"
expect_output "the groups are numbered without the blank lines" "group 2 of 2 (1 spec files)"
expect_output "the merged report is read" "543 of 1000 lines"

printf '#!/usr/bin/env bash\necho spec/a/one_spec.cr\nexit 3\n' > "$project/scripts/groups"
expect "a failing groups command fails before any build" 64 COVERAGE_GROUPS_COMMAND=scripts/groups "STUB_GROUP_JSON_1=$half"
expect_output "a failing groups command fails before any build: the refusal names its reason" "coverage: COVERAGE_GROUPS_COMMAND failed"
expect_no_build "a failing groups command builds nothing"
expect "a groups pipeline whose first stage fails fails" 64 "COVERAGE_GROUPS_COMMAND=false | echo spec/a/one_spec.cr" "STUB_GROUP_JSON_1=$half"
expect_output "a groups pipeline whose first stage fails fails: the refusal names its reason" "coverage: COVERAGE_GROUPS_COMMAND failed"
expect_no_build "a failing groups pipeline builds nothing"
expect "a groups command that prints one group is read without a merge" 0 "COVERAGE_GROUPS_COMMAND=echo spec/two_spec.cr" "STUB_GROUP_JSON_1=$half"
expect_output "one printed group is measured on its own" "543 of 1000 lines"
if grep -q '^merge ' "$STUB_LOG"; then list_of_failures+=("one printed group is not merged"); else passes=$((passes + 1)); fi
printf '#!/usr/bin/env bash\necho\necho " "\n' > "$project/scripts/groups"
expect "a groups command that prints only blank lines fails" 64 COVERAGE_GROUPS_COMMAND=scripts/groups
expect_output "a groups command that prints only blank lines fails: the refusal names its reason" "coverage: no spec files to measure"
expect_no_build "a groups command that prints only blank lines builds nothing"

expect "a failing spec fails the run with its status" 5 "STUB_GROUP_JSON_1=$half" STUB_KCOV_STATUS_1=5
expect_output "a failing spec still prints the coverage it reached" "543 of 1000 lines"
expect_output "a failing spec names its status" "coverage: the specs failed under kcov (status 5)"

two_folders="$(printf '{"files": [{"file": "%s/src/cli.cr", "covered_lines": "60", "total_lines": "100"}, {"file": "%s/src/lsp/a.cr", "covered_lines": "30", "total_lines": "100"}]}' "$project" "$project")"
echo "30.0" > "$project/.coverage-floor-lsp"
echo "60.0" > "$project/.coverage-floor"
expect "two floors both met pass" 0 "STUB_GROUP_JSON_1=$two_folders" "COVERAGE_PART=src/lsp/ .coverage-floor-lsp"
expect_output "the part's own scope is reported" "Line coverage of src/lsp/"
expect_output "the rest of src/ is reported" "Line coverage of src/ outside src/lsp/"
echo "60.1" > "$project/.coverage-floor"
expect "the main floor missed while the part's floor is met fails" 1 "STUB_GROUP_JSON_1=$two_folders" "COVERAGE_PART=src/lsp/ .coverage-floor-lsp"
expect_output "the main floor missed names the rest of src/" "of src/ outside src/lsp/ is below the floor of 60.1%"
echo "60.0" > "$project/.coverage-floor"
echo "30.1" > "$project/.coverage-floor-lsp"
expect "the part's floor missed fails" 1 "STUB_GROUP_JSON_1=$two_folders" "COVERAGE_PART=src/lsp/ .coverage-floor-lsp"
expect_output "the part's floor missed names the part" "of src/lsp/ is below the floor of 30.1%"
expect "a one-word COVERAGE_PART fails" 64 "STUB_GROUP_JSON_1=$two_folders" "COVERAGE_PART=src/lsp/"
expect_output "a one-word COVERAGE_PART fails: the refusal names its reason" "coverage: COVERAGE_PART is"
expect_no_build "a one-word COVERAGE_PART builds nothing"
expect "a three-word COVERAGE_PART fails" 64 "STUB_GROUP_JSON_1=$two_folders" "COVERAGE_PART=src/lsp/ .coverage-floor-lsp extra"
expect_output "a three-word COVERAGE_PART fails: the refusal names its reason" "coverage: COVERAGE_PART is"
expect_no_build "a malformed COVERAGE_PART builds nothing"
rm "$project/.coverage-floor-lsp"
expect "a missing part floor file fails" 64 "STUB_GROUP_JSON_1=$two_folders" "COVERAGE_PART=src/lsp/ .coverage-floor-lsp"
expect_output "a missing part floor file fails: the refusal names its reason" "coverage: no floor file .coverage-floor-lsp"

echo "54.3" > "$project/.coverage-floor"
mkdir -p "$project/coverage" && echo keep > "$project/coverage/earlier-output"
for unsafe in . .. /tmp ../x a/../b; do
  expect "COVERAGE_DIR=$unsafe is refused" 64 "STUB_GROUP_JSON_1=$half" "COVERAGE_DIR=$unsafe"
  expect_output "COVERAGE_DIR=$unsafe is refused: the refusal names its reason" "coverage: COVERAGE_DIR must be a folder inside this one"
  if [ -f "$project/coverage/earlier-output" ]; then passes=$((passes + 1)); else list_of_failures+=("COVERAGE_DIR=$unsafe leaves the earlier output alone"); fi
  expect_no_build "COVERAGE_DIR=$unsafe builds nothing"
done
rm -rf "$project/coverage"
expect "an empty COVERAGE_DIR falls back to coverage" 0 "STUB_GROUP_JSON_1=$half" "COVERAGE_DIR="
if [ -f "$project/coverage/specs-1.cr" ]; then passes=$((passes + 1)); else list_of_failures+=("an empty COVERAGE_DIR writes to coverage/"); fi
expect "COVERAGE_DIR=out/cov is used" 0 "STUB_GROUP_JSON_1=$half" "COVERAGE_DIR=out/cov"
if [ -d "$project/out/cov" ]; then passes=$((passes + 1)); else list_of_failures+=("COVERAGE_DIR=out/cov holds the output"); fi
expect_output "a deeper COVERAGE_DIR requires back to the project" "entry: require \"../../spec/a/one_spec.cr\""
mkdir -p "$scratch/bin-without-kcov"
ln -sf "$scratch/bin/crystal" "$scratch/bin-without-kcov/crystal"
ln -sf "$(command -v bash)" "$scratch/bin-without-kcov/bash"
expect "a missing kcov fails before any build" 64 "STUB_GROUP_JSON_1=$half" "PATH=$scratch/bin-without-kcov"
expect_output "a missing kcov fails before any build: the refusal names its reason" "coverage: kcov is not on PATH"
expect_no_build "a missing kcov builds nothing"

# Shares: three groups, measured in two shares and merged. The shares are
# measured in the project itself, as each CI job does in its own checkout.
rm -rf "$project/coverage"
echo "x = 1" > "$project/src/x.cr"
: > "$project/spec/three_spec.cr"
printf '#!/usr/bin/env bash\necho spec/a/one_spec.cr\necho spec/two_spec.cr\necho ./spec/three_spec.cr\n' > "$project/scripts/groups"
shares="$project/shares"
# measure_share NAME STATUS GROUPS_COMMAND ENV... measures one share and keeps
# it as shares/NAME, as the CI artifact does.
measure_share() {
  local name="$1" wanted="$2" command="$3"
  shift 3
  expect "share $name is measured" "$wanted" COVERAGE_SHARE_ONLY=1 "COVERAGE_GROUPS_COMMAND=$command" \
    "STUB_GROUP_JSON_1=$half" "STUB_GROUP_JSON_2=$half" "$@"
  mkdir -p "$shares"
  rm -rf "${shares:?}/$name"
  mv "$project/coverage/share" "$shares/$name"
}
# expect_merge NAME STATUS ENV... merges what is in shares/.
expect_merge() {
  local name="$1" wanted="$2"
  shift 2
  expect "$name" "$wanted" COVERAGE_MERGE_SHARES=shares COVERAGE_GROUPS_COMMAND=scripts/groups "STUB_MERGED_JSON=$half" "$@"
}
expect_no_report() { # NAME
  if grep -q '^## Line coverage' "$scratch/out"; then list_of_failures+=("$1: a report was printed"); else passes=$((passes + 1)); fi
}
fresh_shares() {
  rm -rf "$shares"
  cp -R "$scratch/good-shares" "$shares"
}
first_share="head -n 2 scripts/groups | grep -o 'spec/.*'; echo spec/two_spec.cr"
last_share="echo spec/three_spec.cr"

echo "99.9" > "$project/.coverage-floor"
measure_share 1 0 "$first_share"
expect_output "a share is measured without the floor check" "coverage: the share of 2 groups is in coverage/share"
expect_no_report "a share is measured without a report"
if grep -q '^merge ' "$STUB_LOG"; then list_of_failures+=("a share is not merged"); else passes=$((passes + 1)); fi
measure_share 2 0 "$last_share"
echo "54.3" > "$project/.coverage-floor"
cp -R "$shares" "$scratch/good-shares"

expect_merge "two shares that hold every group pass" 0 "COVERAGE_SHARE_JOBS=success success"
expect_output "the merged shares are reported" "543 of 1000 lines"
expect_output "kcov merges every group of every share" \
  "merge --merge $project/coverage/kcov-merged $shares/1/kcov/specs-1 $shares/1/kcov/specs-2 $shares/2/kcov/specs-1"
if grep -qE '^(build|kcov) ' "$STUB_LOG"; then list_of_failures+=("a merge builds and measures nothing"); else passes=$((passes + 1)); fi
expect_merge "the job results are optional" 0
echo "54.4" > "$project/.coverage-floor"
expect_merge "merged shares one tenth below the floor fail" 1 "COVERAGE_SHARE_JOBS=success success"
expect_output "merged shares below the floor name it" "is below the floor of 54.4%"
echo "54.3" > "$project/.coverage-floor"

for result in failure cancelled skipped; do
  expect_merge "a job that ended with $result fails the merge" 1 "COVERAGE_SHARE_JOBS=success $result"
  expect_output "a job that ended with $result is named" "coverage: a job this merge depends on ended with \"$result\""
  expect_output "a job that ended with $result still shows the coverage" "543 of 1000 lines"
done
expect_merge "job results that are blank are refused" 64 "COVERAGE_SHARE_JOBS= "
expect_output "job results that are blank are refused: the refusal names its reason" "coverage: COVERAGE_SHARE_JOBS names no result"

mv "$shares/2" "$scratch/away"
expect_merge "a missing share fails" 2 "COVERAGE_SHARE_JOBS=success success"
expect_output "a missing share names its groups" "coverage: no share holds these groups"
if grep -qx "spec/three_spec.cr" "$scratch/out" && ! grep -qx "spec/two_spec.cr" "$scratch/out"; then passes=$((passes + 1)); else list_of_failures+=("a missing share: exactly its groups are named"); fi
expect_no_report "a missing share"
mkdir "$shares/2"
expect_merge "an empty share folder fails" 2
expect_output "an empty share folder is named" "coverage: share 2 is incomplete or damaged"
expect_no_report "an empty share folder"
rm -rf "$shares" "$scratch/away"
expect_merge "no folder of shares fails" 2
expect_output "no folder of shares: the refusal names its reason" "coverage: COVERAGE_MERGE_SHARES: no folder \"shares\""
mkdir "$shares"
expect_merge "a folder without any share fails" 2
expect_output "a folder without any share names the groups" "coverage: no share holds these groups"

for file in groups status sources sha256sums kcov/specs-2/specs-2/metadata/0a1b2c3d; do
  fresh_shares
  rm "$shares/1/$file"
  expect_merge "a share without its $file fails" 2
  expect_output "a share without its $file is named" "coverage: share 1 is incomplete or damaged"
  fresh_shares
  : > "$shares/1/$file"
  expect_merge "a share whose $file is empty fails" 2
  expect_output "a share whose $file is empty is named" "coverage: share 1 is incomplete or damaged"
done
fresh_shares
cp -R "$shares/2" "$shares/3"
expect_merge "a group in two shares fails" 2
expect_output "a group in two shares: the refusal names its reason" "coverage: groups in more than one share"
fresh_shares
printf '#!/usr/bin/env bash\necho spec/a/one_spec.cr\necho spec/two_spec.cr\n' > "$scratch/two-groups"
chmod +x "$scratch/two-groups"
expect_merge "a share with a group outside the list fails" 2 "COVERAGE_GROUPS_COMMAND=$scratch/two-groups"
expect_output "a share with a group outside the list: the refusal names its reason" "coverage: groups in more than one share, or not in the list of groups"
echo "x = 2" > "$project/src/x.cr"
expect_merge "shares measured on other sources fail" 2
expect_output "shares measured on other sources: the refusal names its reason" "coverage: share 1 was measured on other sources"
echo "x = 1" > "$project/src/x.cr"

# reseal SHARE writes its checksums again, so that only the changed content is
# left to refuse.
reseal() {
  (cd "$shares/$1" && find groups status sources kcov -type f -exec sha256sum {} + | LC_ALL=C sort > sha256sums)
}
fresh_shares
echo "ok" > "$shares/1/status"
reseal 1
expect_merge "a share whose spec status is not a number fails" 2
expect_output "a share whose spec status is not a number is named" "coverage: share 1 has no spec status"
fresh_shares
for share in 1 2; do
  rm -r "$shares/$share/kcov/"*
  reseal "$share"
done
expect_merge "shares without any kcov data fail" 2
expect_output "shares without any kcov data: the refusal names its reason" "coverage: the shares hold no kcov data"
fresh_shares
rm -r "$shares/1/kcov/specs-2"
reseal 1
expect_merge "a group that loads nothing from src/ may leave no kcov data" 0
# An uploaded artifact holds files only, so a share whose groups all load
# nothing from src/ comes back without its kcov folder.
fresh_shares
rm -r "$shares/2/kcov/"*
reseal 2
rmdir "$shares/2/kcov"
expect_merge "a share that lost its empty kcov folder passes" 0
fresh_shares
rm -r "$shares/2/kcov"
expect_merge "a share that lost its kcov data fails" 2
expect_output "a share that lost its kcov data is named" "coverage: share 2 is incomplete or damaged"

fresh_shares
measure_share 2 5 "$last_share" STUB_KCOV_STATUS_1=5
expect_output "a share with a failing spec names the status" "coverage: the specs failed under kcov (status 5)"
expect_merge "a failing spec in one share fails the merge with its status" 5 "COVERAGE_SHARE_JOBS=success failure"
expect_output "a failing spec in one share still shows the coverage" "543 of 1000 lines"

rm -rf "$shares"
measure_share whole 0 scripts/groups "STUB_GROUP_JSON_3=$half"
expect_merge "a single share with every group passes" 0
# What actions/download-artifact leaves when it finds one artifact: the share's
# files straight in shares/.
mv "$shares/whole" "$scratch/away"
rm -rf "$shares"
mv "$scratch/away" "$shares"
expect_merge "a single share without a folder of its own passes" 0
expect_output "a single share without a folder of its own is reported" "543 of 1000 lines"
echo "changed" >> "$shares/groups"
expect_merge "a changed single share without a folder of its own fails" 2
expect_output "a changed single share without a folder of its own is named" "coverage: share shares is incomplete or damaged"
fresh_shares
mv "$shares/1" "$scratch/away"
rm -rf "$shares"
mv "$scratch/away" "$shares"
expect_merge "a single share that lacks a group fails" 2 "COVERAGE_SHARE_JOBS=success failure"
expect_output "a single share that lacks a group: the refusal names its reason" "coverage: no share holds these groups"
expect_output "a single share that lacks a group names it" "spec/three_spec.cr"
expect_no_report "a single share that lacks a group"
rm -rf "$shares"
expect "a group for which kcov wrote nothing fails its share" 2 COVERAGE_SHARE_ONLY=1 COVERAGE_GROUPS_COMMAND=scripts/groups STUB_KCOV_WRITES_NOTHING=1
expect_output "a group for which kcov wrote nothing is named" "coverage: kcov left no result for group 1"
if [ -f "$project/coverage/share/sha256sums" ]; then list_of_failures+=("a share without a kcov result stays unfinished"); else passes=$((passes + 1)); fi

fresh_shares
expect "COVERAGE_SHARE_ONLY=2 is refused" 64 COVERAGE_SHARE_ONLY=2
expect_output "COVERAGE_SHARE_ONLY=2 is refused: the refusal names its reason" "coverage: COVERAGE_SHARE_ONLY is 1 or empty"
expect_merge "measuring and merging at once is refused" 64 COVERAGE_SHARE_ONLY=1
expect_output "measuring and merging at once: the refusal names its reason" "exclude each other"
expect "job results without shares are refused" 64 COVERAGE_SHARE_JOBS=success
expect_output "job results without shares: the refusal names its reason" "coverage: COVERAGE_SHARE_JOBS goes with COVERAGE_MERGE_SHARES"
for output_folder in shares shares/out; do
  expect_merge "shares that COVERAGE_DIR=$output_folder overlaps are refused" 64 "COVERAGE_DIR=$output_folder"
  expect_output "COVERAGE_DIR=$output_folder over the shares: the refusal names its reason" "must be apart"
done
if [ -f "$shares/1/groups" ]; then passes=$((passes + 1)); else list_of_failures+=("refused settings leave the shares alone"); fi
rm -rf "$shares"

rm "$project/spec/a/one_spec.cr" "$project/spec/two_spec.cr" "$project/spec/three_spec.cr"
expect "no spec files fails" 64
expect_output "no spec files fails: the refusal names its reason" "coverage: no spec files to measure"
expect_no_build "no spec files builds nothing"

for failure in ${list_of_failures[@]+"${list_of_failures[@]}"}; do echo "coverage_test failed: $failure" >&2; done
echo "coverage_test: $passes passed, ${#list_of_failures[@]} failed"
[ "${#list_of_failures[@]}" -eq 0 ]
