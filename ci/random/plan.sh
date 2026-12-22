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

# add_split KIND FIRST_SEED WORKLOADS JOBS
add_split() {
  local seed=$2 job count
  for ((job = 0; job < $4; job++)); do
    count=$(($3 / $4 + (job < $3 % $4 ? 1 : 0)))
    add "$1" "$seed" "$count"
    seed=$((seed + count))
  done
}

case $KIND in
  # The sets with foreign keys, the slowest first and in small jobs. "full" adds
  # the other standing sets.
  keys | full)
    add_split orphans 4750000 5000 5
    add_split focused 50000 2000 4
    add_split focused 30000 2000 2
    add_split differences 4740000 5000 3
    add_split rebuild 4760000 5000 3
    add_split actions 4730000 10000 2
    add_split deferred 4720000 10000 2
    if [[ $KIND == full ]]; then
      add selfrefs 4710000 10000
      add cascades 110000 2000
      add cascades 130000 2000
      add mixed 20261221 2000
      add mixed 352202612 2000
      add mixed 352390 3000
      add upserts 70000 2000
      add upserts 90000 2000
      add cascades 130900 1
    fi
    ;;
  all)
    add deferred 4720000 10000
    add selfrefs 4710000 10000
    add actions 4730000 10000
    add focused 30000 2000
    add focused 50000 2000
    add orphans 4750000 5000
    add rebuild 4760000 5000
    add differences 4740000 5000
    add cascades 110000 2000
    add cascades 130000 2000
    add mixed 20261221 2000
    add mixed 352202612 2000
    add mixed 352390 3000
    add upserts 70000 2000
    add upserts 90000 2000
    add cascades 130900 1
    # The scripts of KeyForms are a set of their own: forms, first seed 0,
    # 43848 workloads.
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
  *) fail "the set must be all, keys, full, cascades, mixed, focused, upserts, selfrefs, deferred, actions, differences, orphans, rebuild or forms" ;;
esac

matrix=$(IFS=,; echo "{\"set\":[${rows[*]}]}")
echo "$matrix"
{
  echo "matrix=$matrix"
  echo "commit=$COMMIT"
} >> "${GITHUB_OUTPUT:-/dev/stdout}"
