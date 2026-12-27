#!/usr/bin/env bash
# Tests scripts/coverage-groups.sh at its edges in scratch copies of the
# scripts folder: no spec file, files that are not specs, one spec file, a
# directory at the group size and one file over it, the smaller groups of
# spec/grant/associations, the SPEC_GROUP_MAX_FILES override, and the shares of
# --share K/N at their smallest and largest numbers and one past them. Then checks
# that the groups of this repository list every spec file exactly once, that
# its shares hold every group exactly once for any number of shares, and
# that in none a spec loads Grant before a later one loads spec/spec_helper.cr
# (sizes 12, the CI default, and 5, the VM measurement's). The Coverage
# workflow runs it.
#
#   scripts/coverage-groups_test.sh
set -euo pipefail

scripts_folder="$(cd "$(dirname "$0")" && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
passed=0 failed=0

# Makes a fresh folder holding the scheduler and the given files, and
# prints its path.
folder_with() {
  local folder
  folder="$(mktemp -d "$scratch/case.XXXXXX")"
  mkdir -p "$folder/scripts"
  cp "$scripts_folder/coverage-groups.sh" "$scripts_folder/spec-groups.sh" "$folder/scripts/"
  cp "$scripts_folder/coverage_shares.rb" "$scripts_folder/coverage-seconds.tsv" "$folder/scripts/"
  for file in "$@"; do
    mkdir -p "$folder/$(dirname "$file")"
    : > "$folder/$file"
  done
  echo "$folder"
}

# spec_files DIR FIRST LAST prints DIR/f01_spec.cr .. DIR/fLAST_spec.cr.
spec_files() {
  local number
  for number in $(seq "$2" "$3"); do printf '%s/f%02d_spec.cr\n' "$1" "$number"; done
}

# expect NAME STATUS EXPECTED_OUTPUT [VAR=VALUE ...] -- FILE...: runs the
# script among FILE... with the given environment and the arguments in
# list_of_arguments, and compares its exit status and its whole output
# (stdout and stderr).
list_of_arguments=()
expect() {
  local name="$1" wanted_status="$2" wanted_output="$3"
  shift 3
  local list_of_settings=()
  while [ "$1" != -- ]; do list_of_settings+=("$1"); shift; done
  shift
  local folder status=0 output
  folder="$(folder_with "$@")"
  output="$(cd "$folder" && env ${list_of_settings[@]+"${list_of_settings[@]}"} scripts/coverage-groups.sh ${list_of_arguments[@]+"${list_of_arguments[@]}"} 2>&1)" || status=$?
  if [ "$status" = "$wanted_status" ] && [ "$output" = "$wanted_output" ]; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    printf 'coverage-groups_test failed: %s: exit %s, wanted %s\n--- output\n%s\n--- wanted\n%s\n' \
      "$name" "$status" "$wanted_status" "$output" "$wanted_output" >&2
  fi
}

none="coverage-groups: no spec files under spec/"
expect "no spec folder fails" 66 "$none" -- README.md
expect "files that are not specs count as none" 66 "$none" -- spec/spec_helper.cr spec/support/helper.cr
expect "one spec file makes one group" 0 "spec/a_spec.cr" -- spec/a_spec.cr spec/spec_helper.cr
expect "twelve files in a directory make one group" 0 \
  "$(spec_files spec/grant 1 12 | tr '\n' ' ' | sed 's/ $//')" -- $(spec_files spec/grant 1 12)
expect "thirteen files in a directory make a group of twelve and one of one" 0 \
  "$(spec_files spec/grant 1 12 | tr '\n' ' ' | sed 's/ $//')
spec/grant/f13_spec.cr" -- $(spec_files spec/grant 1 13)
expect "three association specs make one group" 0 \
  "$(spec_files spec/grant/associations 1 3 | tr '\n' ' ' | sed 's/ $//')" -- $(spec_files spec/grant/associations 1 3)
expect "four association specs make a group of three and one of one" 0 \
  "$(spec_files spec/grant/associations 1 3 | tr '\n' ' ' | sed 's/ $//')
spec/grant/associations/f04_spec.cr" -- $(spec_files spec/grant/associations 1 4)
expect "SPEC_GROUP_MAX_FILES=4 makes groups of four" 0 \
  "$(spec_files spec/grant 1 4 | tr '\n' ' ' | sed 's/ $//')
spec/grant/f05_spec.cr" SPEC_GROUP_MAX_FILES=4 -- $(spec_files spec/grant 1 5)

# Shares of three groups: 13 files in spec/a (12 and 1) and one in spec/b.
# Unknown groups use their size medians. In this fixture the twelve-file
# group is the heaviest, followed by two equal one-file groups.
list_of_three_groups=($(spec_files spec/a 1 13) spec/b/f01_spec.cr)
group_of_twelve="$(spec_files spec/a 1 12 | tr '\n' ' ' | sed 's/ $//')"
usage="usage: scripts/coverage-groups.sh [--share K/N], with 1 <= K <= N <= 999"
list_of_arguments=(--share 1/1)
expect "the only share holds every group" 0 "$group_of_twelve
spec/a/f13_spec.cr
spec/b/f01_spec.cr" -- "${list_of_three_groups[@]}"
list_of_arguments=(--share 1/2)
expect "the first of two shares holds the heaviest group" 0 "$group_of_twelve" -- "${list_of_three_groups[@]}"
list_of_arguments=(--share 2/2)
expect "the last of two shares holds the other groups" 0 "spec/a/f13_spec.cr
spec/b/f01_spec.cr" -- "${list_of_three_groups[@]}"
list_of_arguments=(--share 3/3)
expect "as many shares as groups: the last share holds one group" 0 "spec/b/f01_spec.cr" -- "${list_of_three_groups[@]}"
list_of_arguments=(--share 4/4)
expect "more shares than groups: a share without a group fails" 66 \
  "coverage-groups: no group for share 4/4: there are more shares than groups" -- "${list_of_three_groups[@]}"
list_of_arguments=(--share 1/999)
expect "the largest number of shares is accepted" 0 "$group_of_twelve" -- "${list_of_three_groups[@]}"
for refused in 0/2 3/2 1/0 1/1000 01/2 1 1/2/3 a/b -1/2 ""; do
  list_of_arguments=(--share "$refused")
  expect "share \"$refused\" is refused" 64 "$usage" -- "${list_of_three_groups[@]}"
done
list_of_arguments=(--share)
expect "--share without a value is refused" 64 "$usage" -- "${list_of_three_groups[@]}"
list_of_arguments=(--shard 1/2)
expect "an unknown argument is refused" 64 "$usage" -- "${list_of_three_groups[@]}"
list_of_arguments=(--share 1/1)
expect "a share of no spec files fails" 66 "$none" -- README.md
list_of_arguments=()

# This repository: its groups, each in exactly one share. 6 is what
# coverage.yml uses; the others are the smallest number, a prime, and one
# share per group.
every_group="$("$scripts_folder/coverage-groups.sh" | LC_ALL=C sort)"
number_of_groups="$(echo "$every_group" | wc -l | tr -d ' ')"
for number_of_shares in 1 6 7 "$number_of_groups"; do
  shared="$(for share in $(seq 1 "$number_of_shares"); do
    "$scripts_folder/coverage-groups.sh" --share "$share/$number_of_shares" || echo "share $share failed"
  done | LC_ALL=C sort)"
  if [ "$shared" = "$every_group" ]; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    echo "coverage-groups_test failed: $number_of_shares shares do not hold every group of the repository exactly once" >&2
    diff <(echo "$shared") <(echo "$every_group") >&2 || true
  fi
done

# This repository: every spec file in exactly one group.
grouped="$("$scripts_folder/coverage-groups.sh" | tr ' ' '\n' | LC_ALL=C sort)"
present="$(cd "$scripts_folder/.." && find spec -name '*_spec.cr' | LC_ALL=C sort)"
if [ "$grouped" = "$present" ]; then
  passed=$((passed + 1))
else
  failed=$((failed + 1))
  echo "coverage-groups_test failed: the groups do not list every spec file of the repository exactly once" >&2
  diff <(echo "$grouped") <(echo "$present") >&2 || true
fi

# A spec that requires only a local spec_helper (spec/grant/query/spec_helper.cr)
# loads Grant without BigDecimal support, and spec/spec_helper.cr then refuses
# to compile in the same program. Such a spec builds beside one that loads
# spec/spec_helper.cr only when that one comes first, so in no group may the
# first spec that loads Grant be one of them while a later one loads
# spec/spec_helper.cr (specs that load neither are passed over).
repository="$(cd "$scripts_folder/.." && pwd)"

# Prints the files FILE requires by relative path (wildcards left out),
# one absolute path per line.
relative_requires() {
  local file="$1" required
  sed -n 's/^require "\(\.[^"*]*\)"$/\1/p' "$file" | while read -r required; do
    required="${required%.cr}.cr"
    echo "$(cd "$(dirname "$file")/$(dirname "$required")" 2>/dev/null && pwd)/$(basename "$required")"
  done
}

# Prints how SPEC_FILE (relative to the repository) loads Grant, following
# relative requires: "main" when it reaches spec/spec_helper.cr, "own" when it
# reaches src/grant.cr (which settles BigDecimal support) without it, "none"
# otherwise.
how_grant_is_loaded() {
  local list_of_pending=("$repository/$1") visited=" " file required reaches_grant=false
  while [ "${#list_of_pending[@]}" -gt 0 ]; do
    file="${list_of_pending[0]}"
    list_of_pending=("${list_of_pending[@]:1}")
    case "$visited" in *" $file "*) continue ;; esac
    visited="$visited$file "
    [ "$file" = "$repository/spec/spec_helper.cr" ] && { echo main; return; }
    case "$file" in "$repository/src/grant.cr") reaches_grant=true; continue ;; "$repository/src/"*) continue ;; esac
    [ -f "$file" ] || continue
    while read -r required; do
      [ -n "$required" ] && list_of_pending+=("$required")
    done < <(relative_requires "$file")
  done
  if $reaches_grant; then echo own; else echo none; fi
}

for size in 12 5; do
  list_of_bad_groups=()
  while read -r -a list_of_group_files; do
    # The first spec that loads Grant settles BigDecimal support for the group.
    own_file=""
    for spec_file in "${list_of_group_files[@]}"; do
      case "$(how_grant_is_loaded "$spec_file")" in
        own) [ -n "$own_file" ] || own_file="$spec_file" ;;
        main)
          if [ -n "$own_file" ]; then list_of_bad_groups+=("$own_file"); fi
          break
          ;;
      esac
    done
  done < <(SPEC_GROUP_MAX_FILES="$size" "$scripts_folder/coverage-groups.sh")
  if [ "${#list_of_bad_groups[@]}" -eq 0 ]; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    echo "coverage-groups_test failed: with SPEC_GROUP_MAX_FILES=$size these specs load Grant before a later spec of their group loads spec/spec_helper.cr: ${list_of_bad_groups[*]}" >&2
  fi
done

echo "coverage-groups_test: $passed passed, $failed failed"
[ "$failed" -eq 0 ]
ruby --disable-gems "$scripts_folder/coverage_shares_test.rb"
