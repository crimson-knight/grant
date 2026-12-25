#!/usr/bin/env bash
# Measures the line coverage of src/ with kcov: builds the specs with debug
# information, runs them under kcov, and checks the result against the floor
# in .coverage-floor (scripts/coverage_report.cr). The coverage job in CI runs
# it; it needs Crystal and kcov on PATH and the shards installed.
#
#   scripts/coverage.sh                 every spec file
#   scripts/coverage.sh SPEC_FILE...    only these (a partial measurement)
#
# Settings, all optional:
#   CRYSTAL                       the compiler (default: crystal)
#   COVERAGE_DIR                  the spec binaries and kcov's output, a folder inside
#                                 this one that is emptied first (default: coverage)
#   COVERAGE_PART="PREFIX FILE"   gives the files under PREFIX a floor of their own in
#                                 FILE (amber_cli keeps src/amber_lsp/ in
#                                 .coverage-floor-amber-lsp); .coverage-floor then
#                                 covers the rest of src/
#   COVERAGE_GROUPS_COMMAND       a command that prints one group of spec files per
#                                 line (space-separated); each group is built and run
#                                 under kcov on its own and kcov merges the results,
#                                 for a suite too large to compile as one program
#   COVERAGE_BUILD_FLAGS          extra compiler flags (space-separated) for every build
#   COVERAGE_ALLOW_MISSING_FLOOR  set to 1 to report without a floor file (the first
#                                 measurement); otherwise a missing floor file fails
#
# Several machines can each measure a share of the groups, and one more merges them:
#   COVERAGE_SHARE_ONLY           set to 1 to measure the groups and stop before the
#                                 report: COVERAGE_DIR/share then holds kcov's data for
#                                 them, ready to be copied to the merging machine
#   COVERAGE_MERGE_SHARES         a folder that holds one such share folder per entry:
#                                 nothing is built, the shares are merged and reported.
#                                 The groups are given as for a whole run, and each has
#                                 to be in exactly one share. A folder that is itself
#                                 a share counts as the only one. The checkout has the same
#                                 commit and the same path as the measuring ones, since
#                                 kcov leaves out a source file it does not find unchanged
#   COVERAGE_SHARE_JOBS           with COVERAGE_MERGE_SHARES: the results of the CI jobs
#                                 the merge depends on (space-separated); after the
#                                 report, anything other than "success" fails the run
#
# Exit status: the spec run's status when a spec fails, else 1 below a floor
# or after an unsuccessful job, 2 for unusable input (a missing, repeated or
# damaged share too), 64 for a wrong setting, 0 at or above every floor.
set -euo pipefail

crystal="${CRYSTAL:-crystal}"
out="${COVERAGE_DIR:-coverage}"

# The settings are checked before any build.
[[ "$out" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*(/[A-Za-z0-9_][A-Za-z0-9_.-]*)*$ && "$out" != *..* ]] \
  || { echo "coverage: COVERAGE_DIR must be a folder inside this one, such as coverage (it is emptied first)" >&2; exit 64; }
# The entry files live in $out and require each spec relative to it (Crystal
# resolves `require "./x"` and `require "../x"` from the requiring file and
# takes no absolute path), so one "../" per level of $out leads back here.
slashes_in_out="${out//[^\/]/}"
back_to_project="../"
for ((level = 0; level < ${#slashes_in_out}; level++)); do back_to_project+="../"; done
command -v kcov >/dev/null || { echo "coverage: kcov is not on PATH" >&2; exit 64; }
command -v "$crystal" >/dev/null || { echo "coverage: $crystal is not on PATH" >&2; exit 64; }
list_of_build_flags=()
if [ -n "${COVERAGE_BUILD_FLAGS:-}" ]; then read -r -a list_of_build_flags <<<"$COVERAGE_BUILD_FLAGS"; fi
part_prefix="" part_floor="" part_extra=""
if [ -n "${COVERAGE_PART:-}" ]; then
  read -r part_prefix part_floor part_extra <<<"$COVERAGE_PART"
  [ -n "$part_prefix" ] && [ -n "$part_floor" ] && [ -z "$part_extra" ] \
    || { echo "coverage: COVERAGE_PART is \"PREFIX FLOOR_FILE\"" >&2; exit 64; }
fi
share_only="${COVERAGE_SHARE_ONLY:-}"
[[ "$share_only" =~ ^1?$ ]] || { echo "coverage: COVERAGE_SHARE_ONLY is 1 or empty" >&2; exit 64; }
shares_folder=""
if [ -n "${COVERAGE_MERGE_SHARES+set}" ]; then
  [ -z "$share_only" ] || { echo "coverage: COVERAGE_SHARE_ONLY and COVERAGE_MERGE_SHARES exclude each other" >&2; exit 64; }
  [ -d "$COVERAGE_MERGE_SHARES" ] || { echo "coverage: COVERAGE_MERGE_SHARES: no folder \"$COVERAGE_MERGE_SHARES\"" >&2; exit 2; }
  shares_folder="$(cd "$COVERAGE_MERGE_SHARES" && pwd -P)"
  output_folder="$(pwd -P)/$out"
  if [[ "$shares_folder/" == "$output_folder/"* || "$output_folder/" == "$shares_folder/"* ]]; then
    echo "coverage: COVERAGE_MERGE_SHARES and COVERAGE_DIR (emptied first) must be apart" >&2; exit 64
  fi
fi
if [ -n "${COVERAGE_SHARE_JOBS+set}" ]; then
  [ -n "$shares_folder" ] || { echo "coverage: COVERAGE_SHARE_JOBS goes with COVERAGE_MERGE_SHARES" >&2; exit 64; }
  [[ "$COVERAGE_SHARE_JOBS" =~ [^[:space:]] ]] || { echo "coverage: COVERAGE_SHARE_JOBS names no result" >&2; exit 64; }
fi
list_of_floor_files=(.coverage-floor)
if [ -n "$part_floor" ]; then list_of_floor_files+=("$part_floor"); fi
if [ "${COVERAGE_ALLOW_MISSING_FLOOR:-}" != 1 ]; then
  for floor_file in "${list_of_floor_files[@]}"; do
    [ -f "$floor_file" ] || { echo "coverage: no floor file $floor_file (COVERAGE_ALLOW_MISSING_FLOOR=1 reports without one)" >&2; exit 64; }
  done
fi

# One group per line; blank lines are skipped. A failing groups command fails
# the run, so a partial list never passes for the whole suite.
list_of_groups=()
if [ -n "${COVERAGE_GROUPS_COMMAND:-}" ]; then
  groups_output="$(bash -o pipefail -c "$COVERAGE_GROUPS_COMMAND")" \
    || { echo "coverage: COVERAGE_GROUPS_COMMAND failed" >&2; exit 64; }
  while IFS= read -r line; do
    if [[ "$line" =~ [^[:space:]] ]]; then list_of_groups+=("$line"); fi
  done <<<"$groups_output"
elif [ "$#" -gt 0 ]; then
  list_of_groups=("$*")
else
  every_spec_file="$(find spec -name '*_spec.cr' | LC_ALL=C sort | tr '\n' ' ')"
  if [[ "$every_spec_file" =~ [^[:space:]] ]]; then list_of_groups=("$every_spec_file"); fi
fi
[ "${#list_of_groups[@]}" -gt 0 ] || { echo "coverage: no spec files to measure" >&2; exit 64; }

# Every spec file is checked before anything is deleted or built. Each group
# becomes one entry file of `require` lines, as `crystal spec` builds, so a
# spec that requires another spec file loads it where it asks for it.
list_of_entries=()
list_of_group_sizes=()
list_of_group_lines=()
for group in "${list_of_groups[@]}"; do
  read -r -a list_of_spec_files <<<"$group"
  [ "${#list_of_spec_files[@]}" -gt 0 ] || { echo "coverage: no spec files to measure" >&2; exit 64; }
  entry_text="" group_line=""
  for spec_file in "${list_of_spec_files[@]}"; do
    [ -f "$spec_file" ] || { echo "coverage: no spec file $spec_file" >&2; exit 64; }
    spec_file="${spec_file#./}"
    [[ "$spec_file" =~ ^[A-Za-z0-9_][A-Za-z0-9_./-]*\.cr$ && "$spec_file" != *..* ]] \
      || { echo "coverage: refused spec file $spec_file (a path inside this folder: letters, digits, _ . / -)" >&2; exit 64; }
    entry_text+="require \"$back_to_project$spec_file\""$'\n'
    group_line+="${group_line:+ }$spec_file"
  done
  list_of_entries+=("$entry_text")
  list_of_group_sizes+=("${#list_of_spec_files[@]}")
  list_of_group_lines+=("$group_line")
done
source_folder="$(pwd -P)/src"

# A share folder holds:
#   groups      its groups, one per line, as this script reads them
#   status      the status of its spec run
#   sources     the checksum of every Crystal file under src/, with its full path
#   kcov/       the metadata folder kcov wrote for each group, which kcov --merge reads;
#               a copy that leaves out empty folders has none when every group is empty
#   sha256sums  the checksums of all of the above
checksums_of_sources() {
  find "$source_folder" -type f -name '*.cr' -exec sha256sum {} + | LC_ALL=C sort
}
checksums_of_share() {
  local list_of_parts=(groups status sources)
  if [ -d "$1/kcov" ]; then list_of_parts+=(kcov); fi
  (cd "$1" && find "${list_of_parts[@]}" -type f -exec sha256sum {} + | LC_ALL=C sort)
}

# Checks every share folder before anything is merged: it is as it was written,
# from the same sources, and together the shares hold each group exactly once.
# Sets list_of_kcov_folders and spec_status.
read_shares() {
  local share checksums sources found_groups="" missing_groups surplus_groups share_status kcov_folder
  sources="$(checksums_of_sources)"
  # actions/download-artifact puts a single artifact straight into its folder,
  # and each of several into a folder of its own.
  local list_of_shares=("$shares_folder"/*)
  if [ -f "$shares_folder/sha256sums" ]; then list_of_shares=("$shares_folder"); fi
  for share in "${list_of_shares[@]}"; do
    [ -d "$share" ] || continue
    checksums="$(checksums_of_share "$share" 2>/dev/null)" && [ -f "$share/sha256sums" ] && [ "$checksums" = "$(cat "$share/sha256sums")" ] \
      || { echo "coverage: share $(basename "$share") is incomplete or damaged" >&2; exit 2; }
    [ "$sources" = "$(cat "$share/sources")" ] \
      || { echo "coverage: share $(basename "$share") was measured on other sources, or in another folder" >&2; exit 2; }
    found_groups+="$(cat "$share/groups")"$'\n'
    share_status="$(cat "$share/status")"
    [[ "$share_status" =~ ^[0-9]+$ ]] || { echo "coverage: share $(basename "$share") has no spec status" >&2; exit 2; }
    if [ "$share_status" -ne 0 ] && [ "$spec_status" -eq 0 ]; then spec_status="$share_status"; fi
    for kcov_folder in "$share"/kcov/*; do
      if [ -d "$kcov_folder" ]; then list_of_kcov_folders+=("$kcov_folder"); fi
    done
  done
  found_groups="$(printf '%s' "$found_groups" | LC_ALL=C sort)"
  missing_groups="$(LC_ALL=C comm -23 <(printf '%s\n' "${list_of_group_lines[@]}" | LC_ALL=C sort) <(printf '%s\n' "$found_groups"))"
  surplus_groups="$(LC_ALL=C comm -13 <(printf '%s\n' "${list_of_group_lines[@]}" | LC_ALL=C sort) <(printf '%s\n' "$found_groups" | sed '/^$/d'))"
  if [ -n "$missing_groups" ]; then
    printf 'coverage: no share holds these groups (its job failed, was canceled or uploaded nothing):\n%s\n' "$missing_groups" >&2
  fi
  if [ -n "$surplus_groups" ]; then
    printf 'coverage: groups in more than one share, or not in the list of groups:\n%s\n' "$surplus_groups" >&2
  fi
  [ -z "$missing_groups$surplus_groups" ] || exit 2
  [ "${#list_of_kcov_folders[@]}" -gt 0 ] || { echo "coverage: the shares hold no kcov data" >&2; exit 2; }
}

rm -rf "$out"
mkdir -p "$out"
# An absolute path: kcov preloads a library from its output folder into every
# child process, and children that start in another folder (a spec that runs
# the CLI from a temporary folder) only find it by an absolute path.
out="$(cd "$out" && pwd -P)"
"$crystal" run scripts/coverage_report.cr -- --self-test

# Each group is built with debug information and run under kcov into its own
# folder; kcov ends with the spec run's status. Every group runs even after a
# failure, so a failing spec still shows the coverage the suite reached.
spec_status=0
list_of_kcov_folders=()
if [ -n "$shares_folder" ]; then
  read_shares
  list_of_entries=()
fi
for index in ${list_of_entries[@]+"${!list_of_entries[@]}"}; do
  group_number=$((index + 1))
  binary="$out/specs-$group_number"
  entry="$binary.cr"
  printf '%s' "${list_of_entries[$index]}" > "$entry"
  echo "coverage: group $group_number of ${#list_of_groups[@]} (${list_of_group_sizes[$index]} spec files)"
  "$crystal" build --debug ${list_of_build_flags[@]+"${list_of_build_flags[@]}"} -o "$binary" "$entry"
  group_status=0
  kcov --include-path="$source_folder" "$out/kcov-$group_number" "$binary" --no-color || group_status=$?
  if [ "$group_status" -ne 0 ] && [ "$spec_status" -eq 0 ]; then spec_status="$group_status"; fi
  list_of_kcov_folders+=("$out/kcov-$group_number")
  rm -f "$binary"
done

if [ -n "$share_only" ]; then
  share="$out/share"
  mkdir -p "$share/kcov"
  printf '%s\n' "${list_of_group_lines[@]}" > "$share/groups"
  echo "$spec_status" > "$share/status"
  checksums_of_sources > "$share/sources"
  for index in "${!list_of_kcov_folders[@]}"; do
    name="specs-$((index + 1))"
    # kcov writes both when it ends; a group that loads nothing from src/ has
    # an empty metadata folder.
    [ -f "${list_of_kcov_folders[$index]}/$name/coverage.json" ] && [ -d "${list_of_kcov_folders[$index]}/$name/metadata" ] \
      || { echo "coverage: kcov left no result for group $((index + 1))" >&2; exit 2; }
    mkdir -p "$share/kcov/$name/$name"
    cp -R "${list_of_kcov_folders[$index]}/$name/metadata" "$share/kcov/$name/$name/metadata"
  done
  checksums_of_share "$share" > "$share/sha256sums"
  echo "coverage: the share of ${#list_of_group_lines[@]} groups is in ${COVERAGE_DIR:-coverage}/share"
  if [ "$spec_status" -ne 0 ]; then echo "coverage: the specs failed under kcov (status $spec_status)" >&2; fi
  exit "$spec_status"
fi

if [ "${#list_of_kcov_folders[@]}" -eq 1 ] && [ -z "$shares_folder" ]; then
  coverage_json="${list_of_kcov_folders[0]}/specs-1/coverage.json"
else
  kcov --merge "$out/kcov-merged" "${list_of_kcov_folders[@]}"
  coverage_json="$out/kcov-merged/kcov-merged/coverage.json"
fi

# Prints the report for one scope and returns its status: FLOOR_FILE (left out
# only when it is missing and COVERAGE_ALLOW_MISSING_FLOOR=1), then the scope
# options for coverage_report.cr.
report_scope() {
  local floor_file="$1"
  shift
  local list_of_floor_arguments=()
  if [ -f "$floor_file" ]; then list_of_floor_arguments=("$floor_file"); fi
  "$crystal" run scripts/coverage_report.cr -- "$coverage_json" ${list_of_floor_arguments[@]+"${list_of_floor_arguments[@]}"} "$@"
}

report_status=0
if [ -n "$part_prefix" ]; then
  report_scope .coverage-floor --outside "$part_prefix" || report_status=$?
  part_status=0
  report_scope "$part_floor" --within "$part_prefix" || part_status=$?
  if [ "$part_status" -gt "$report_status" ]; then report_status="$part_status"; fi
else
  report_scope .coverage-floor || report_status=$?
fi

if [ "$spec_status" -ne 0 ]; then
  echo "coverage: the specs failed under kcov (status $spec_status)" >&2
  exit "$spec_status"
fi
for job_result in ${COVERAGE_SHARE_JOBS:-}; do
  if [ "$job_result" != success ]; then
    echo "coverage: a job this merge depends on ended with \"$job_result\" (all: $COVERAGE_SHARE_JOBS)" >&2
    if [ "$report_status" -eq 0 ]; then report_status=1; fi
  fi
done
exit "$report_status"
