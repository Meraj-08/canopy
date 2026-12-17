"""Unit tests for the 6-clock Canopy Brain benchmark suite."""
import unittest

from canopy_brain.benchmark_suite import run_all_benchmarks


class TestBenchmarkSuite(unittest.TestCase):
    def test_all_six_benchmarks_pass_latency_budgets(self) -> None:
        report = run_all_benchmarks(iterations=40)
        self.assertEqual(report["suite"], "canopy_brain_6_clock_benchmark")
        self.assertEqual(len(report["metrics"]), 6)
        self.assertTrue(report["all_passed"], f"Benchmark budget exceeded: {report}")
        for metric in report["metrics"]:
            self.assertGreater(metric["ops_per_sec"], 100.0)
            self.assertLessEqual(metric["p95_ms"], metric["budget_p95_ms"])


if __name__ == "__main__":
    unittest.main()
