"""Regression tests for the independent verifier; no database is needed."""
import contextlib
import importlib.util
import io
from pathlib import Path
import unittest


spec = importlib.util.spec_from_file_location(
    "verify_kpis", Path(__file__).resolve().parents[1] / "workspace/python/verify_kpis.py")
verify_kpis = importlib.util.module_from_spec(spec)
spec.loader.exec_module(verify_kpis)


class VerifyKpisTests(unittest.TestCase):
    def setUp(self):
        self.expected = {"app-a": {"KPI-01": 2, "KPI-03": 1.25, "KPI-06": 1},
                         "app-b": {"KPI-01": 0, "KPI-03": None, "KPI-06": 0}}
        self.rows = [(kpi, app, "2026-11-25", value)
                     for app, values in self.expected.items() for kpi, value in values.items()]

    def verify(self, rows, expected=None):
        with contextlib.redirect_stdout(io.StringIO()) as output:
            result = verify_kpis.verify_observed(self.expected if expected is None else expected, rows)
        return result, output.getvalue()

    def test_complete_values_and_unknown_metric_pass(self):
        self.assertEqual(self.verify(self.rows)[0], 0)

    def test_missing_application_fails_even_if_remaining_values_match(self):
        result, output = self.verify(self.rows[:3])
        self.assertGreater(result, 0)
        self.assertIn("MISSING", output)
        self.assertIn("app-b", output)

    def test_missing_single_kpi_fails(self):
        self.assertGreater(self.verify(self.rows[:-1])[0], 0)

    def test_duplicate_comparison_fails(self):
        self.assertGreater(self.verify(self.rows + self.rows[:1])[0], 0)

    def test_unexpected_application_fails(self):
        self.assertGreater(self.verify(self.rows + [("KPI-01", "unexpected", "2026-11-25", 0)])[0], 0)

    def test_unknown_is_not_the_same_as_zero(self):
        rows = [(kpi, app, day, 0 if value is None else value) for kpi, app, day, value in self.rows]
        self.assertGreater(self.verify(rows)[0], 0)

    def test_verifier_requires_at_least_one_expected_application(self):
        self.assertGreater(self.verify([], expected={})[0], 0)

    def test_unverified_kpis_are_ignored(self):
        self.assertEqual(self.verify(self.rows + [("KPI-02", "app-a", "2026-11-25", 12)])[0], 0)

    def test_numeric_mismatch_fails(self):
        self.assertGreater(self.verify([("KPI-01", "app-a", "2026-11-25", 3)] + self.rows[1:])[0], 0)

    def test_bun_lock_skips_uninstalled_optional_peer_dep(self):
        sample = '{"workspaces":{"":{"dependencies":{"pkg-a":"^1.0.0"}}},"packages":{"pkg-a":["pkg-a@1.0.0","",{"peerDependencies":{"missing-peer":"^2.0.0"}}]}}'
        parsed = verify_kpis.parse_bun_lock(sample)
        self.assertEqual(parsed, {("NPM:pkg-a", "1.0.0"): (False, True)})


if __name__ == "__main__":
    unittest.main()
