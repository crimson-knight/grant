#!/usr/bin/env python3
"""Resolve the performance budget for this operating system and Crystal toolchain."""
import argparse
import json
import math
import os
import platform
import re
import shutil
import subprocess
import sys
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent
DEFAULT_BUDGETS = ROOT / "bench" / "budgets.json"


class BudgetSelectionError(RuntimeError):
    pass


def positive_number(value, field):
    if type(value) not in (int, float) or value <= 0 or not math.isfinite(value):
        raise BudgetSelectionError(f"{field} must be a positive finite number")
    return value


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise BudgetSelectionError(f"duplicate JSON field {key!r}")
        result[key] = value
    return result


def load_json(path):
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8"), object_pairs_hook=unique_object)
    except (OSError, json.JSONDecodeError) as error:
        raise BudgetSelectionError(f"cannot read JSON {path}: {error}") from error
    if not isinstance(data, dict):
        raise BudgetSelectionError(f"expected a JSON object in {path}")
    return data


def crystal_binary() -> str:
    return os.environ.get("CRYSTAL_BIN", "crystal-alpha")


def platform_key() -> str:
    system = platform.system().lower()
    executable = crystal_binary()
    resolved = shutil.which(executable) or executable
    try:
        result = subprocess.run([resolved, "--version"], check=True, capture_output=True, text=True)
    except (OSError, subprocess.CalledProcessError) as error:
        raise BudgetSelectionError("cannot identify Crystal toolchain using %r --version: %s" % (executable, error)) from error

    version_match = re.search(r"\bCrystal\s+([0-9]+\.[0-9]+\.[0-9]+)\b", result.stdout + result.stderr)
    if version_match is None:
        raise BudgetSelectionError("cannot parse Crystal version from %r --version output" % executable)

    flavor = "crystal-alpha" if "alpha" in Path(executable).name.lower() else "crystal"
    return "%s-%s-%s" % (system, flavor, version_match.group(1))


def select_budget(budgets_path: Path = DEFAULT_BUDGETS) -> tuple[str, dict]:
    budgets_path = Path(budgets_path)
    key = platform_key()
    budgets = load_json(budgets_path).get("platform_budgets")
    if not isinstance(budgets, dict):
        raise BudgetSelectionError("missing platform budgets")
    if key not in budgets:
        available = ", ".join(sorted(budgets)) or "none"
        raise BudgetSelectionError("no performance budget for %s (available: %s); calibrate this platform/toolchain and add its block to %s" % (key, available, budgets_path))

    block = budgets[key]
    if not isinstance(block, dict):
        raise BudgetSelectionError(f"invalid budget for {key}")
    if block.get("status") != "measured":
        note = block.get("note", "no measured budget is configured")
        raise BudgetSelectionError("performance budget for %s is not enforceable: %s" % (key, note))
    return key, block


def status(budgets_path: Path = DEFAULT_BUDGETS) -> tuple[str, str, str]:
    budgets_path = Path(budgets_path)
    key = platform_key()
    budgets = load_json(budgets_path).get("platform_budgets")
    if not isinstance(budgets, dict):
        raise BudgetSelectionError("missing platform budgets")
    block = budgets.get(key)
    if block is None:
        available = ", ".join(sorted(budgets)) or "none"
        raise BudgetSelectionError("no performance budget for %s (available: %s); calibrate this platform/toolchain and add its block to %s" % (key, available, budgets_path))
    return key, block.get("status", "unset"), block.get("note", "")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("key", "status"))
    parser.add_argument("--budgets", type=Path, default=DEFAULT_BUDGETS)
    args = parser.parse_args()

    try:
        if args.command == "key":
            print(platform_key())
        else:
            key, state, note = status(args.budgets)
            print("%s %s%s" % (key, state, (": " + note) if note else ""))
    except BudgetSelectionError as error:
        print(str(error), file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
