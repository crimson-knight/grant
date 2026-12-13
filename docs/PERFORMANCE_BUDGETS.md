# Performance budgets

Grant gates compile memory and SQLite lifecycle performance in CI. Measured
values, limits, source revisions, and the commands that produced them live in
[`bench/budgets.json`](../bench/budgets.json) and
[`docs/performance/perf03_measurements.jsonl`](performance/perf03_measurements.jsonl).

## What is budgeted

The compile checker runs five serial probes with an empty `CRYSTAL_CACHE_DIR`:

- semantic RSS for 200 associated models with one query;
- debug RSS for the lifecycle benchmark and the association regression spec;
- semantic query and association slopes from 10 to 200 models.

The Linux check uses Crystal Alpha 1.22.3 incremental-10 and Minecart
2025.11.25.10. CI verifies the compiler bottle and resolver source hashes and
runs the frozen installer. [Calibration run 49043420637](https://github.com/crimson-knight/grant/actions/runs/49043420637)
collected three cold samples per probe on commit `32524bb2`. Its final
requirement for an existing measured block failed as intended. The artifact
ID and SHA-256 are recorded with the new block in `bench/budgets.json`.

| Compile probe | Maximum observed | Enforced limit |
| --- | ---: | ---: |
| 200 models, one association query | 897.0 MB | 941.8 MB |
| Association slope | 5.340 MB/model | 5.6 MB/model |
| Association regressions, debug | 1,488.2 MB | 1,637.0 MB |
| Lifecycle, debug | 673.4 MB | 740.8 MB |
| Query slope | 4.506 MB/model | 4.7 MB/model |

The 200-model association and query slopes each use separate 10-model
and 200-model builds. A slope describes growth per model. Only a peak
measurement establishes the memory consumed by an individual build.

The runtime checker covers every Grant operation in
[`bench/lifecycle_bench.cr`](../bench/lifecycle_bench.cr): object build, create,
find, indexed page, load-all, count, update, and destroy. It checks both mean
microseconds and allocated bytes per operation.

## Platform and toolchain blocks

`bench/budgets.json` selects a separate block using `platform.system()` and the
selected compiler's `--version`. The key includes the OS, compiler flavor, and
version, such as `darwin-crystal-alpha-1.21.0` or
`linux-crystal-1.21.0`. A missing or calibration-only block makes `check` fail
with a clear error; a result from one platform is never used as another
platform's budget.

CI selects `linux-crystal-alpha-1.22.3`. The earlier Darwin Alpha and Linux
stock Crystal 1.21.0 blocks retain their original measurements. The toolchain
and Grant source changed, so those numbers do not isolate the effect of
sharing query work. This PR adds an Alpha baseline and leaves both historical
limits unchanged.

## Measurement conditions

Each compile measurement uses an empty cache and one worker. The checker
requires exactly the five named workloads, with their original parameters.
It adds 5% to the largest semantic sample and 10% to the largest debug sample.

The lifecycle benchmark embeds its adapter, compiler version, platform key
and compiler worker count. The runtime checker matches these fields to the
selected budget and verifies the variant, 2,000 iterations, five numbered
rounds, all eight distinct operations and their timed iteration counts.
It rejects missing, duplicate, Boolean, nonpositive or nonfinite measurements.
Runtime limits use three release samples. Local limits add 10% to the
largest mean and allocation per operation. On shared CI runners, time may
reach 1.5 times the largest mean. Allocations may grow by at most 5%, rounded
up to the next byte.

## Measure locally

Use the locked dependencies, the selected Alpha toolchain, and the machine's
`crystal-slot` limiter. Set `CRYSTAL_SLOT` to its path if it is not on `PATH`.

```sh
shards-alpha install --frozen
export CRYSTAL_SLOT=/path/to/crystal-slot
export CRYSTAL_BIN=crystal-alpha
export CRYSTAL_WORKERS=1

# Enforce the selected platform's compile budgets.
python3 scripts/compile_memory.py check --json-output /tmp/perf03-compile-check.json

# Take a non-enforcing compile calibration and print a paste-ready JSON block.
python3 scripts/compile_memory.py calibrate --runs 3 > /tmp/perf03-compile-calibration.json

# Build and run the lifecycle benchmark, then check the selected platform's limits.
BENCH_ADAPTER=sqlite "$CRYSTAL_SLOT" crystal-alpha build --release bench/lifecycle_bench.cr -o /tmp/grant-lifecycle
BENCH_DATABASE_URL=sqlite3:/tmp/grant-lifecycle.db /tmp/grant-lifecycle \
  --iterations 2000 --rounds 5 --grant-only --label perf03-builder \
  --json /tmp/grant-lifecycle.json
python3 scripts/check_runtime_budget.py check /tmp/grant-lifecycle.json --mode local

# Or let the runtime calibrator build, run, and print the paste-ready block.
BENCH_ADAPTER=sqlite python3 scripts/check_runtime_budget.py calibrate --runs 3 \
  > /tmp/perf03-runtime-calibration.json
```

On Linux, include `--link-flags=-Wl,--no-export-dynamic` on a manual lifecycle
build. The calibrators add the appropriate Linux linker flag automatically.
Calibration never enforces current limits; it runs the measurements and prints
the maximum of its samples, measured values, limits with stated headroom, and
commands/environment to reproduce them. Review this JSON before copying its
compile or runtime block into the matching platform budget. The compile probe
uses one Crystal worker because the local crystal-alpha scheduler stalled on
the 200-model association slope with its default worker count. CI also sets one
worker so the probe has the same execution shape. Calibration records this
condition in its paste-ready block; do not copy a budget across worker counts.

The workflow requires a measured block and always invokes both checkers on
a successful run. It uploads the raw compile and lifecycle reports. New
platforms need separately reviewed calibration evidence before enforcement.

## Raise a budget

A budget change needs a measured explanation. Measure the same workload with
the same platform and toolchain, append the before/after values and exact
commands to `docs/performance/perf03_measurements.jsonl`, and set `measured_*`
and limit values in the appropriate platform block using the documented
headroom. Update the PERF03 results in `docs/compile_memory.md` when a compile
result changes.

Every PR that changes `bench/budgets.json` must say which compile probe or
lifecycle operation grew, by how much, and why the extra cost is needed. Include
the before/after measurement and command. A budget change without that
explanation does not establish that the additional cost is acceptable.
