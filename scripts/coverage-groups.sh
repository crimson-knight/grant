#!/usr/bin/env bash
# Prints the spec groups the coverage job builds, one group of spec files per
# line, for scripts/coverage.sh (COVERAGE_GROUPS_COMMAND=scripts/coverage-groups.sh).
# Grant's whole suite is too large to compile as one program (see
# scripts/spec-groups.sh), so coverage.sh builds and runs each group on its
# own and merges kcov's results. A build with --debug needs more memory than a
# plain one, so spec/grant/associations, whose files define the most models,
# comes in groups of 3 here; other directories keep spec-groups.sh's 12 files
# a group, which fit a GitHub runner. A smaller machine sets
# SPEC_GROUP_MAX_FILES lower (the Linux VM measurement used 5).
#
# With --share K/N it prints only the K-th of N shares, for the CI jobs that
# measure side by side. Always read the current groups. coverage_shares.rb
# assigns complete groups by duration, longest first to the lightest share.
# coverage-seconds.tsv contains the seconds and exact ordered files measured
# in Grant run 52018747378 (db92d74f). Time each group from its start until
# the next group or the end of its share, rounding to the nearest second.
# A changed group gets the median for its size, then the overall median.
#
#   scripts/coverage-groups.sh [--share K/N]
#
# Environment (the same knobs as scripts/spec-groups.sh):
#   SPEC_GROUP_MAX_FILES      spec files per group (default: 12)
#   SPEC_GROUP_DIR_MAX_FILES  per-directory override (default here:
#                             spec/grant/associations=3)
#   SPEC_GROUP_WEIGHTS        when set, use spec-groups.sh's original
#                             directory weights instead of measured times
#
# Exits 64 for a wrong argument and 66 when there is no spec file to group, or
# no group for this share (more shares than groups).
# scripts/coverage-groups_test.sh tests it.
set -euo pipefail

cd "$(dirname "$0")/.."

list_of_share_arguments=()
timed_share=""
if [ "$#" -gt 0 ]; then
  # Whole numbers of up to three digits, 1 <= K <= N.
  if ! [[ "$#" -eq 2 && "$1" = --share && "$2" =~ ^([1-9][0-9]{0,2})/([1-9][0-9]{0,2})$ ]] \
    || [ "${BASH_REMATCH[1]}" -gt "${BASH_REMATCH[2]}" ]; then
    echo "usage: scripts/coverage-groups.sh [--share K/N], with 1 <= K <= N <= 999" >&2; exit 64
  fi
  if [ -n "${SPEC_GROUP_WEIGHTS+x}" ]; then
    list_of_share_arguments=(--shard "$2")
  else
    timed_share="$2"
  fi
fi

none="coverage-groups: no spec files under spec/"
[ -d spec ] && [ -n "$(find spec -name '*_spec.cr' -print -quit)" ] || { echo "$none" >&2; exit 66; }

list_of_groups="$(SPEC_GROUP_DIR_MAX_FILES="${SPEC_GROUP_DIR_MAX_FILES-spec/grant/associations=3}" \
  scripts/spec-groups.sh --list-files ${list_of_share_arguments[@]+"${list_of_share_arguments[@]}"})"
if [ -n "$timed_share" ]; then
  list_of_groups="$(printf '%s\n' "$list_of_groups" | ruby --disable-gems scripts/coverage_shares.rb "$timed_share")"
fi
[ -n "$list_of_groups" ] || { echo "coverage-groups: no group for share ${2:-1/1}: there are more shares than groups" >&2; exit 66; }
echo "$list_of_groups"
