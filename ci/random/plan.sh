#!/bin/bash
# Checks the inputs and writes the matrix of random sets to GITHUB_OUTPUT.
# Inputs come from the environment: COMMIT (40 hex digits), KIND, FIRST_SEED,
# WORKLOADS and PARALLEL_JOBS. KIND "all" runs the standing sets below.
set -euo pipefail

fail() { echo "::error::$1"; exit 2; }
number() { [[ $2 =~ ^[1-9][0-9]{0,9}$ ]] || fail "$1 must be a whole number from 1 to 9999999999"; }

[[ $COMMIT =~ ^[0-9a-f]{40}$ ]] || fail "the commit must be a full SHA of 40 hex digits"
rows=()
add() { rows+=("{\"kind\":\"$1\",\"seed\":\"$2\",\"count\":\"$3\"}"); }

case $KIND in
  all)
    add cascades 110000 2000
    add cascades 130000 2000
    add mixed 20261221 2000
    add mixed 352202612 2000
    add mixed 352390 3000
    add focused 30000 2000
    add focused 50000 2000
    add upserts 70000 2000
    add upserts 90000 2000
    add cascades 130900 1
    add selfrefs 4710000 10000
    add deferred 4720000 10000
    add actions 4730000 10000
    add differences 4740000 5000
    add orphans 4750000 5000
    add rebuild 4760000 5000
    # The scripts of KeyForms without an old orphan; 131544 in all.
    add forms 0 10962
    add forms 10962 10962
    add forms 21924 10962
    add forms 32886 10962
    ;;
  cascades | mixed | focused | upserts | selfrefs | deferred | actions | differences | orphans | rebuild | forms)
    [[ $FIRST_SEED == 0 ]] || number "the first seed" "$FIRST_SEED"
    number "the number of workloads" "$WORKLOADS"
    number "the number of parallel jobs" "$PARALLEL_JOBS"
    ((WORKLOADS <= 200000)) || fail "at most 200000 workloads"
    ((PARALLEL_JOBS <= 16)) || fail "at most 16 parallel jobs"
    ((PARALLEL_JOBS <= WORKLOADS)) || fail "more jobs than workloads"
    seed=$FIRST_SEED
    for ((job = 0; job < PARALLEL_JOBS; job++)); do
      count=$((WORKLOADS / PARALLEL_JOBS + (job < WORKLOADS % PARALLEL_JOBS ? 1 : 0)))
      add "$KIND" "$seed" "$count"
      seed=$((seed + count))
    done
    ;;
  *) fail "the set must be all, cascades, mixed, focused, upserts, selfrefs, deferred, actions, differences, orphans, rebuild or forms" ;;
esac

matrix=$(IFS=,; echo "{\"set\":[${rows[*]}]}")
echo "$matrix"
{
  echo "matrix=$matrix"
  echo "commit=$COMMIT"
} >> "${GITHUB_OUTPUT:-/dev/stdout}"
