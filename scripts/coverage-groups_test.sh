#!/usr/bin/env bash
# Tests scripts/coverage-groups.sh at its edges in scratch copies of the
# scripts folder: no spec file, files that are not specs, one spec file, a
# directory at the group size and one file over it, the smaller groups of
# spec/grant/associations, and the SPEC_GROUP_MAX_FILES override. Then checks
# that the groups of this repository list every spec file exactly once and
# that in none a spec loads Grant before a later one loads spec/spec_helper.cr
# (sizes 12, the CI default, and 5, the VM measurement's). The coverage job runs it before each
# measurement.
#
#   scripts/coverage-groups_test.sh
set -euo pipefail

scripts_folder="$(cd "$(dirname "$0")" && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
passed=0 failed=0

# Makes a fresh folder holding the two scripts and the given files, and
# prints its path.
folder_with() {
  local folder
  folder="$(mktemp -d "$scratch/case.XXXXXX")"
  mkdir -p "$folder/scripts"
  cp "$scripts_folder/coverage-groups.sh" "$scripts_folder/spec-groups.sh" "$folder/scripts/"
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
# script among FILE... with the given environment and compares its exit
# status and its whole output (stdout and stderr).
expect() {
  local name="$1" wanted_status="$2" wanted_output="$3"
  shift 3
  local list_of_settings=()
  while [ "$1" != -- ]; do list_of_settings+=("$1"); shift; done
  shift
  local folder status=0 output
  folder="$(folder_with "$@")"
  output="$(cd "$folder" && env ${list_of_settings[@]+"${list_of_settings[@]}"} scripts/coverage-groups.sh 2>&1)" || status=$?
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
