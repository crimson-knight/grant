#!/bin/bash
# Checks the inputs and writes the matrix of random sets to GITHUB_OUTPUT.
# Inputs come from the environment: COMMIT (40 hex digits), KIND, FIRST_SEED,
# WORKLOADS and PARALLEL_JOBS. "full", "keys", "restrict" and "check" run the
# standing sets below. RELEASED, the commit of the last release, is the highest
# tag of the form v1.2.3 at `origin`, unless the environment names another.
set -euo pipefail

fail() { echo "::error::$1"; exit 2; }
number() { [[ $2 =~ ^[1-9][0-9]{0,9}$ ]] || fail "$1 must be a whole number from 1 to 9999999999"; }

[[ $COMMIT =~ ^[0-9a-f]{40}$ ]] || fail "the commit must be a full SHA of 40 hex digits"
released=${RELEASED:-$(git ls-remote --tags origin 'refs/tags/v*' | sed -n 's#^\([0-9a-f]*\)[[:space:]]*refs/tags/\(v[0-9]*\.[0-9]*\.[0-9]*\)\^{}$#\2 \1#p' | sort -V | tail -1 | cut -d' ' -f2)}
[[ $released =~ ^[0-9a-f]{40}$ ]] || fail "found no commit of the last release"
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
    add numbers 4770000 5000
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
  # A look at every kind, for a change of the gate itself.
  check)
    add orphans 4750000 300
    add differences 4740000 400
    add rebuild 4760000 300
    add actions 4731000 600
    add cascades 110000 300
    add mixed 352202612 300
    add numbers 4770000 300
    ;;
  # The sets that draw RESTRICT keys.
  restrict)
    add_split cascades 110000 2000 2
    add_split cascades 130000 2000 2
    add_split mixed 20261221 2000 2
    add_split mixed 352202612 2000 2
    add_split mixed 352390 3000 2
    add_split upserts 70000 2000 2
    add_split upserts 90000 2000 2
    ;;
  cascades | mixed | focused | upserts | selfrefs | deferred | actions | differences | orphans | rebuild | numbers | forms)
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
  *) fail "the set must be full, keys, restrict, check, cascades, mixed, focused, upserts, selfrefs, deferred, actions, differences, orphans, rebuild, numbers or forms" ;;
esac

matrix=$(IFS=,; echo "{\"set\":[${rows[*]}]}")
echo "$matrix"
{
  echo "matrix=$matrix"
  echo "commit=$COMMIT"
  echo "released=$released"
} >> "${GITHUB_OUTPUT:-/dev/stdout}"
