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
# Environment (the same knobs as scripts/spec-groups.sh):
#   SPEC_GROUP_MAX_FILES      spec files per group (default: 12)
#   SPEC_GROUP_DIR_MAX_FILES  per-directory override (default here:
#                             spec/grant/associations=3)
#
# Exits 66 when there is no spec file to group. scripts/coverage-groups_test.sh
# tests it.
set -euo pipefail

cd "$(dirname "$0")/.."

none="coverage-groups: no spec files under spec/"
[ -d spec ] && [ -n "$(find spec -name '*_spec.cr' -print -quit)" ] || { echo "$none" >&2; exit 66; }

list_of_groups="$(SPEC_GROUP_DIR_MAX_FILES="${SPEC_GROUP_DIR_MAX_FILES-spec/grant/associations=3}" \
  scripts/spec-groups.sh --list-files)"
[ -n "$list_of_groups" ] || { echo "$none" >&2; exit 66; }
echo "$list_of_groups"
