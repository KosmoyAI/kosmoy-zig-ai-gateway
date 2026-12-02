import copy
import importlib.util
import json
from pathlib import Path
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
spec = importlib.util.spec_from_file_location("public_evidence", ROOT / "scripts/check-public-evidence.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class PublicEvidenceTests(unittest.TestCase):
    def setUp(self):
        self.path = next((ROOT / module.PREFIX).glob("*/*.json"))
        self.run = json.loads(self.path.read_text())

    def check_run(self, run):
        module.check({str(self.path.relative_to(ROOT)): json.dumps(run).encode()})

    def test_actual_comparison_passes(self):
        self.check_run(self.run)

    def test_rust_column_requires_five_balanced_rounds(self):
        self.run["columns"]["litellm-rust"] = copy.deepcopy(self.run["columns"]["litellm"])
        with self.assertRaises(ValueError):
            self.check_run(self.run)
        self.run["settings"]["KOSMOY_BENCH_ROUNDS"] = "5"
        self.run["settings"]["KOSMOY_BENCH_STREAM"] = "false"
        self.run["compatibility_exceptions"] = {"litellm-rust": "buffered metadata exception"}
        for column in self.run["columns"].values():
            column["rounds"] = [copy.deepcopy(column["rounds"][0]) for _ in range(5)]
        self.check_run(self.run)

    def test_private_column_and_missing_comparator_rejected(self):
        for name in ("fastapi", "go"):
            run = copy.deepcopy(self.run)
            run["columns"][name] = run["columns"].pop("bifrost")
            with self.assertRaises(ValueError):
                self.check_run(run)

    def test_false_valid_flag_cannot_hide_errors(self):
        self.run["columns"]["gateway"]["rounds"][0]["http_errors"] = 1
        with self.assertRaises(ValueError):
            self.check_run(self.run)


if __name__ == "__main__":
    unittest.main()
