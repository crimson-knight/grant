#!/usr/bin/env bash
# Prints the spec groups the coverage job builds, one group of spec files per
# line, for scripts/coverage.sh (COVERAGE_GROUPS_COMMAND=scripts/coverage-groups.sh).
# Grant's whole suite is too large to compile as one program (see
# scripts/spec-groups.sh). A build with --debug needs more memory than a plain
# one, so spec/grant/associations, whose files define the most models, comes
# in groups of 3 here; most of a group's build memory is Grant and the shared
# spec models, so other directories keep spec-groups.sh's 12 files a group.
#
# Environment (the same knobs as scripts/spec-groups.sh):
#   SPEC_GROUP_MAX_FILES      spec files per group (default: 12)
#   SPEC_GROUP_DIR_MAX_FILES  per-directory override (default here:
#                             spec/grant/associations=3)
set -euo pipefail

cd "$(dirname "$0")/.."

SPEC_GROUP_DIR_MAX_FILES="${SPEC_GROUP_DIR_MAX_FILES-spec/grant/associations=3}" \
  scripts/spec-groups.sh --list-files
