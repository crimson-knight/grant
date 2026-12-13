"""Exercise the real check paths with single-fault measurements."""
import copy
import io
import json
import math
import os
import tempfile
import unittest
from contextlib import redirect_stdout, redirect_stderr
from pathlib import Path
from unittest.mock import patch

import check_runtime_budget as runtime
import compile_memory as compiler
import performance_budget_platform as platform


INVALID = (None, True, False, "1", 0, -1, math.nan, math.inf, -math.inf)


class BudgetTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.path = self.root / "bench" / "budgets.json"
        self.path.parent.mkdir()
        self.result_path = self.root / "result.json"
        self.data = json.loads(platform.DEFAULT_BUDGETS.read_text())
        self.key = "linux-crystal-1.21.0"
        self.block = self.data["platform_budgets"][self.key]
        self.probes = self.block["compile"]["probes"]
        self.runtime = self.block["runtime"]
        self.operations = self.runtime["operations"]
        for probe in self.probes.values():
            probe["limit_mb"] = 10
        self.result = {
            "label": self.runtime["variant"], "adapter": "sqlite", "iterations": 2000,
            "crystal_version": "1.21.0", "platform_key": self.key, "crystal_workers": "1",
            "list_of_variants": [{
                "variant": self.runtime["variant"],
                "list_of_rounds": [{"round": i} for i in range(1, 6)],
                "list_of_operations": [{
                    "operation": name,
                    "iterations": 12 if name.startswith("load all") else
                                  100 if name.startswith("page") or name == "count" else 1900,
                    "mean_microseconds": budget["ci"]["mean_limit_microseconds"],
                    "bytes_per_operation": budget["ci"]["bytes_limit_per_operation"],
                } for name, budget in self.operations.items()],
            }],
        }
        for context in (patch.object(platform, "platform_key", return_value=self.key),
                        patch.object(compiler, "ROOT", str(self.root)),
                        patch.dict(os.environ, CRYSTAL_WORKERS="1", BENCH_ADAPTER="sqlite"),
                        redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO())):
            context.__enter__()
            self.addCleanup(context.__exit__, None, None, None)

    def compile_check(self, sample=10):
        self.path.write_text(json.dumps(self.data))
        with patch.object(compiler, "measure", return_value=sample), \
             patch.object(compiler, "probe_peak", return_value=sample), \
             patch.object(compiler, "slope", return_value=sample):
            compiler.check(self.result_path)

    def runtime_check(self, result):
        self.path.write_text(json.dumps(self.data))
        self.result_path.write_text(json.dumps(result))
        return runtime.check(self.result_path, self.path, "ci")

    def test_compile_limit_and_next_float_agree_with_report(self):
        self.compile_check()
        self.assertTrue(all(row["passed"] for row in json.loads(
            self.result_path.read_text())["compile_probe_results"].values()))
        log = io.StringIO()
        just_over = math.nextafter(10.0, math.inf)
        with self.assertRaises(SystemExit) as error, redirect_stdout(log):
            self.compile_check(just_over)
        self.assertIn(f"{just_over!r} MB/model (limit 10,", log.getvalue())
        self.assertEqual(error.exception.code, 1)
        report = json.loads(self.result_path.read_text())["compile_probe_results"]
        self.assertEqual(len(report), 5)
        for row in report.values():
            self.assertFalse(row["passed"])
            self.assertGreater(row["measured_mb"], row["limit_mb"])

    def test_compile_missing_empty_partial_and_changed_definitions(self):
        original = copy.deepcopy(self.data)
        for fault in ("missing", "empty", "partial", "modified"):
            with self.subTest(fault=fault):
                self.data = copy.deepcopy(original)
                definitions = self.data["compile_probe_suite"]
                block = self.data["platform_budgets"][self.key]["compile"]
                if fault == "missing":
                    del self.data["compile_probe_suite"], block["probes"]
                elif fault == "empty":
                    definitions.clear()
                    block["probes"].clear()
                elif fault == "partial":
                    del block["probes"][definitions.popitem()[0]]
                else:
                    definitions["assoc_one_200_semantic"]["count"] = 1
                with self.assertRaisesRegex(platform.BudgetSelectionError, "probe"):
                    self.compile_check()

    def test_invalid_compile_values(self):
        probe = next(iter(self.probes.values()))
        for invalid in INVALID:
            with self.subTest(sample=invalid), self.assertRaisesRegex(platform.BudgetSelectionError, "positive finite"):
                self.compile_check(invalid)
            with self.subTest(limit=invalid), patch.dict(probe, limit_mb=invalid), \
                 self.assertRaisesRegex(platform.BudgetSelectionError, "positive finite"):
                self.compile_check()

    def test_runtime_limits_and_one_step_over_each(self):
        self.assertEqual(self.runtime_check(self.result), 0)
        operation = self.result["list_of_variants"][0]["list_of_operations"][0]
        for field in ("mean_microseconds", "bytes_per_operation"):
            with self.subTest(field=field), patch.dict(operation, {field: math.nextafter(operation[field], math.inf)}):
                self.assertEqual(self.runtime_check(self.result), 1)

    def test_default_compiler_identity_survives_calibration(self):
        self.path.write_text(json.dumps(self.data))
        key = "linux-crystal-alpha-1.22.3"
        result = dict(self.result, platform_key=key, crystal_version="1.22.3")
        calls = []

        def run(command, **options):
            if "build" in command:
                self.assertIn("crystal-alpha", command)
                self.assertEqual(options["env"].get("CRYSTAL_BIN"), "crystal-alpha")
                calls.append("build")
            else:
                path = Path(command[command.index("--json") + 1])
                path.write_text(json.dumps(result))
                calls.append("measure")

        with patch.dict(os.environ, {}, clear=True), patch.object(runtime, "platform_key", return_value=key), \
             patch.object(runtime.subprocess, "run", side_effect=run):
            runtime.calibrate(self.path, 1, 2000, 5)
            self.assertNotIn("CRYSTAL_BIN", os.environ)
        self.assertEqual(calls, ["build", "measure"])

    def test_runtime_producer_metadata(self):
        for field, wrong in dict(adapter="pg", iterations=1999, crystal_version="1.22.0",
                                 platform_key="darwin-crystal-1.21.0", crystal_workers="2",
                                 label="raw").items():
            for value in (None, wrong):
                with self.subTest(field=field, value=value):
                    result = copy.deepcopy(self.result)
                    if value is None:
                        del result[field]
                    else:
                        result[field] = value
                    with self.assertRaisesRegex(platform.BudgetSelectionError, field):
                        self.runtime_check(result)

    def test_runtime_rosters(self):
        for key in ("list_of_rounds", "list_of_operations"):
            for fault in ("missing", "empty", "duplicate", "partial", "extra", "altered"):
                with self.subTest(key=key, fault=fault):
                    result = copy.deepcopy(self.result)
                    variant = result["list_of_variants"][0]
                    rows = variant[key]
                    if fault == "missing":
                        del variant[key]
                    elif fault == "empty":
                        rows.clear()
                        if key == "list_of_operations":
                            with patch.dict(self.operations, clear=True), self.assertRaisesRegex(
                                    platform.BudgetSelectionError, "operation"):
                                self.runtime_check(result)
                            continue
                    elif fault == "duplicate":
                        rows[1] = rows[0]
                    elif fault == "partial":
                        rows.pop()
                    elif fault == "extra":
                        rows.append(rows[0])
                    else:
                        rows[0]["round" if key == "list_of_rounds" else "iterations"] = True
                    with self.assertRaisesRegex(platform.BudgetSelectionError, "round|operation|iterations"):
                        self.runtime_check(result)

    def test_runtime_values_and_limits(self):
        operation = self.result["list_of_variants"][0]["list_of_operations"][0]
        limits = self.operations[operation["operation"]]["ci"]
        for row, field in ((operation, "mean_microseconds"), (operation, "bytes_per_operation"),
                           (limits, "mean_limit_microseconds"), (limits, "bytes_limit_per_operation")):
            for invalid in INVALID:
                with self.subTest(field=field, invalid=invalid), patch.dict(row, {field: invalid}), \
                     self.assertRaisesRegex(platform.BudgetSelectionError, "positive finite"):
                    self.runtime_check(self.result)


if __name__ == "__main__":
    unittest.main()
