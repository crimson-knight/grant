#!/usr/bin/env python3
"""Check lifecycle_bench.cr JSON or calibrate platform-specific runtime limits."""
import argparse
import json
import math
import os
import platform
import shlex
import subprocess
import sys
import tempfile
from pathlib import Path

from performance_budget_platform import BudgetSelectionError, crystal_binary, load_json, platform_key, positive_number, select_budget


ROOT = Path(__file__).resolve().parent.parent
DEFAULT_BUDGETS = ROOT / "bench" / "budgets.json"
SLOT = os.environ.get("CRYSTAL_SLOT", "crystal-slot")
VARIANT = "perf03-builder"
ITERATIONS = 2000
ROUNDS = 5


def operation_counts(iterations):
    warmup = max(10, iterations // 20)
    page = max(warmup + 10, iterations // 10) - warmup
    timed = iterations - warmup
    return {
        "build (no database)": timed, "create": timed, "find by id": timed,
        "page of 100 by index": page, f"load all {iterations} rows": 12,
        "count": page, "load and update": timed, "load and destroy": timed,
    }


def require_field(record, name, expected):
    value = record.get(name)
    if type(value) is not type(expected) or value != expected:
        raise BudgetSelectionError(f"expected {name}={expected!r}, measured {value!r}")


def measured_operations(result, key, variant_name, iterations, rounds, workers):
    # Compare the producer's own metadata even when the checker runs elsewhere.
    for name, expected in {
        "adapter": "sqlite", "crystal_workers": workers, "platform_key": key,
        "crystal_version": key.rsplit("-", 1)[1], "iterations": iterations, "label": variant_name,
    }.items():
        require_field(result, name, expected)
    variants = result.get("list_of_variants")
    if not isinstance(variants, list) or len(variants) != 1 or not isinstance(variants[0], dict):
        raise BudgetSelectionError("expected exactly one lifecycle variant")
    variant = variants[0]
    require_field(variant, "variant", variant_name)
    samples = variant.get("list_of_rounds")
    if not isinstance(samples, list) or len(samples) != rounds:
        raise BudgetSelectionError(f"expected {rounds} lifecycle rounds")
    for index, sample in enumerate(samples, 1):
        if not isinstance(sample, dict):
            raise BudgetSelectionError(f"invalid round {index}")
        require_field(sample, "round", index)
    counts = operation_counts(iterations)
    rows = variant.get("list_of_operations")
    if not isinstance(rows, list) or len(rows) != len(counts):
        raise BudgetSelectionError("expected the complete lifecycle operation list")
    measured = {}
    for row in rows:
        name = row.get("operation") if isinstance(row, dict) else None
        if not isinstance(name, str) or name not in counts or name in measured:
            raise BudgetSelectionError(f"unexpected or duplicate operation {name!r}")
        require_field(row, "iterations", counts[name])
        for field in ("mean_microseconds", "bytes_per_operation"):
            positive_number(row.get(field), f"{name} {field}")
        measured[name] = row
    return measured


def check(result_path: Path, budgets_path: Path, mode: str) -> int:
    key, platform_budget = select_budget(budgets_path)
    runtime = platform_budget.get("runtime")
    if not isinstance(runtime, dict):
        raise BudgetSelectionError(f"performance budget for {key} has no runtime limits")
    conditions = runtime.get("conditions")
    if not isinstance(conditions, dict):
        raise BudgetSelectionError(f"runtime budget for {key} has no measurement conditions")
    require_field(conditions, "adapter", "sqlite")
    require_field(conditions, "CRYSTAL_WORKERS", "1")
    require_field(runtime, "variant", VARIANT)
    require_field(runtime, "adapter", "sqlite")
    require_field(runtime, "iterations", ITERATIONS)
    require_field(runtime, "rounds", ROUNDS)
    measured = measured_operations(load_json(result_path), key, VARIANT, ITERATIONS, ROUNDS,
                                   conditions["CRYSTAL_WORKERS"])
    expected = runtime.get("operations")
    if not isinstance(expected, dict) or expected.keys() != measured.keys():
        raise BudgetSelectionError("runtime budget must cover every lifecycle operation")
    failures = []
    for name, budget in expected.items():
        operation = measured[name]
        mean = operation["mean_microseconds"]
        bytes_per_operation = operation["bytes_per_operation"]
        limits = budget.get(mode) if isinstance(budget, dict) else None
        if not isinstance(limits, dict):
            raise BudgetSelectionError(f"missing {mode} limits for {name}")
        mean_limit = positive_number(limits.get("mean_limit_microseconds"), f"{name} mean limit")
        bytes_limit = positive_number(limits.get("bytes_limit_per_operation"), f"{name} bytes limit")
        passed = mean <= mean_limit and bytes_per_operation <= bytes_limit
        state = "PASS" if passed else "FAIL"
        print(
            "%s %-26s mean %.3f / %.3f µs; bytes %.1f / %.1f B/op"
            % (state, name, mean, mean_limit, bytes_per_operation, bytes_limit),
            flush=True,
        )
        if not passed:
            failures.append(name)

    if failures:
        print("over the %s runtime budget for %s: %s" % (mode, key, ", ".join(failures)), file=sys.stderr)
        return 1
    return 0


def calibrate(budgets_path: Path, runs: int, iterations: int, rounds: int) -> None:
    if runs < 1 or iterations < 1 or rounds < 1:
        raise ValueError("--runs, --iterations, and --rounds must be positive")

    configuration = load_json(budgets_path).get("runtime_probe", {})
    variant_name = configuration.get("variant", VARIANT)
    key = platform_key()
    crystal = crystal_binary()
    env = dict(os.environ)
    env["CRYSTAL_BIN"] = crystal
    env["BENCH_ADAPTER"] = "sqlite"
    env.setdefault("CRYSTAL_WORKERS", "1")
    bench = ROOT / "bench" / "lifecycle_bench.cr"
    link_flags = ["--link-flags=-Wl,--no-export-dynamic"] if platform.system() == "Linux" else []

    with tempfile.TemporaryDirectory(prefix="grant-runtime-calibration-") as temporary:
        temp = Path(temporary)
        binary = temp / "lifecycle_bench"
        build_command = ([SLOT] if SLOT else []) + [crystal, "build", "--release", "--no-color", *link_flags, str(bench), "-o", str(binary)]
        build_env = dict(env, CRYSTAL_CACHE_DIR=str(temp / "crystal-cache"))
        print("building lifecycle benchmark for %s" % key, file=sys.stderr, flush=True)
        subprocess.run(build_command, cwd=ROOT, env=build_env, check=True, timeout=870)

        raw_runs = []
        for run in range(1, runs + 1):
            result_path = temp / ("lifecycle-%d.json" % run)
            db_path = temp / ("lifecycle-%d.sqlite" % run)
            command = [str(binary), "--iterations", str(iterations), "--rounds", str(rounds), "--grant-only", "--label", variant_name, "--json", str(result_path)]
            database_url = "sqlite3:" + str(db_path)
            run_env = dict(env, BENCH_DATABASE_URL=database_url)
            subprocess.run(command, cwd=ROOT, env=run_env, check=True, stdout=subprocess.DEVNULL)
            raw = load_json(result_path)
            raw_runs.append({
                "run": run,
                "command": shlex.join(command),
                "environment": {"BENCH_DATABASE_URL": database_url, "CRYSTAL_WORKERS": env["CRYSTAL_WORKERS"]},
                "result": raw,
            })
            print("completed runtime calibration run %d/%d" % (run, runs), file=sys.stderr, flush=True)

    by_operation = {}
    for raw in raw_runs:
        measured = measured_operations(raw["result"], key, variant_name, iterations, rounds,
                                       env["CRYSTAL_WORKERS"])
        for name, operation in measured.items():
            by_operation.setdefault(name, []).append(operation)

    operations = {}
    for name, samples in by_operation.items():
        means = [sample["mean_microseconds"] for sample in samples]
        allocations = [sample["bytes_per_operation"] for sample in samples]
        max_mean = max(means)
        max_bytes = max(allocations)
        operations[name] = {
            "measured_mean_microseconds": round(sum(means) / len(means), 6),
            "maximum_observed_mean_microseconds": round(max_mean, 6),
            "measured_bytes_per_operation": round(sum(allocations) / len(allocations), 3),
            "maximum_observed_bytes_per_operation": round(max_bytes, 3),
            "local": {
                "mean_limit_microseconds": round(max_mean * 1.10, 3),
                "bytes_limit_per_operation": math.ceil(max_bytes * 1.10),
            },
            "ci": {
                "mean_limit_microseconds": round(max_mean * 1.50, 3),
                "bytes_limit_per_operation": math.ceil(max_bytes * 1.05),
            },
        }

    calibration_environment = [
        "BENCH_ADAPTER=sqlite",
        "CRYSTAL_BIN=" + crystal,
        "CRYSTAL_SLOT=" + SLOT,
        "CRYSTAL_WORKERS=" + env["CRYSTAL_WORKERS"],
    ]
    link_flags_text = " --link-flags=-Wl,--no-export-dynamic" if link_flags else ""
    result = {
        "platform_key": key,
        "runtime": {
            "adapter": "sqlite",
            "variant": variant_name,
            "iterations": iterations,
            "rounds": rounds,
            "runs_averaged": runs,
            "conditions": {
                "adapter": "sqlite",
                "CRYSTAL_WORKERS": env["CRYSTAL_WORKERS"],
            },
            "local_headroom_percent": 10,
            "ci_time_multiplier": 1.5,
            "ci_bytes_headroom_percent": 5,
            "operations": operations,
            "commands": {
                "calibrate": " ".join(calibration_environment + ["python3", "scripts/check_runtime_budget.py", "calibrate", "--runs", str(runs), "--iterations", str(iterations), "--rounds", str(rounds)]),
                "build": "BENCH_ADAPTER=sqlite CRYSTAL_WORKERS=%s \"${CRYSTAL_SLOT:-crystal-slot}\" \"$CRYSTAL_BIN\" build --release --no-color%s bench/lifecycle_bench.cr -o /tmp/grant-lifecycle" % (env["CRYSTAL_WORKERS"], link_flags_text),
                "run": "BENCH_DATABASE_URL=sqlite3:/tmp/grant-lifecycle.sqlite /tmp/grant-lifecycle --iterations %d --rounds %d --grant-only --label %s --json /tmp/perf03-lifecycle.json" % (iterations, rounds, variant_name),
                "calibration_build_actual": shlex.join(build_command),
            },
            "environment": {
                "BENCH_ADAPTER": "sqlite",
                "CRYSTAL_BIN": crystal,
                "CRYSTAL_SLOT": SLOT,
                "CRYSTAL_WORKERS": env["CRYSTAL_WORKERS"],
            },
        },
        "raw_runs": raw_runs,
    }
    print(json.dumps(result, indent=2, sort_keys=True))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)

    check_parser = subparsers.add_parser("check", help="enforce the selected platform's budget")
    check_parser.add_argument("result", type=Path, help="JSON output written by lifecycle_bench.cr")
    check_parser.add_argument("--budgets", type=Path, default=DEFAULT_BUDGETS)
    check_parser.add_argument("--mode", choices=("local", "ci"), default="local")

    calibrate_parser = subparsers.add_parser("calibrate", help="run lifecycle measurements and print paste-ready JSON")
    calibrate_parser.add_argument("--budgets", type=Path, default=DEFAULT_BUDGETS)
    calibrate_parser.add_argument("--runs", type=int, default=3)
    calibrate_parser.add_argument("--iterations", type=int)
    calibrate_parser.add_argument("--rounds", type=int)

    args = parser.parse_args()
    try:
        if args.command == "check":
            return check(args.result, args.budgets, args.mode)
        configuration = load_json(args.budgets).get("runtime_probe", {})
        iterations = args.iterations if args.iterations is not None else configuration.get("iterations", ITERATIONS)
        rounds = args.rounds if args.rounds is not None else configuration.get("rounds", ROUNDS)
        calibrate(args.budgets, args.runs, iterations, rounds)
        return 0
    except (BudgetSelectionError, ValueError, OSError, subprocess.CalledProcessError) as error:
        print(str(error), file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
