"""Unit tests for the 6-clock Canopy Brain benchmark suite."""
import io
import json
import unittest
from contextlib import redirect_stdout
from unittest.mock import Mock, patch

from canopy_brain.benchmark_suite import main, run_all_benchmarks, run_microbenchmark


class TestBenchmarkSuite(unittest.TestCase):
    def test_empty_microbenchmark_records_no_work_and_fails(self) -> None:
        for iterations in (0, -1):
            with self.subTest(iterations=iterations):
                callback = Mock()
                metric = run_microbenchmark("empty", callback, iterations, budget_p95_ms=5.0)

                callback.assert_not_called()
                self.assertEqual(metric.iterations, 0)
                self.assertEqual(metric.ops_per_sec, 0.0)
                self.assertEqual((metric.p50_ms, metric.p95_ms, metric.p99_ms), (0.0, 0.0, 0.0))
                self.assertFalse(metric.passed)

    def test_suite_fails_when_five_cases_have_no_samples(self) -> None:
        report = run_all_benchmarks(iterations=0)
        metrics = report["metrics"]

        self.assertEqual(len(metrics), 6)
        self.assertFalse(report["all_passed"])
        self.assertEqual([metric["iterations"] for metric in metrics], [0, 0, 0, 0, 0, 50])
        self.assertTrue(all(not metric["passed"] for metric in metrics[:5]))

    def test_over_budget_microbenchmark_retains_measurements(self) -> None:
        callback = Mock()
        with patch(
            "canopy_brain.benchmark_suite.time.perf_counter",
            side_effect=[0.0, 0.0, 0.008, 0.010],
        ):
            metric = run_microbenchmark("slow", callback, 1, budget_p95_ms=5.0)

        callback.assert_called_once_with(0)
        self.assertEqual(metric.iterations, 1)
        self.assertEqual(metric.p95_ms, 8.0)
        self.assertEqual(metric.ops_per_sec, 100.0)
        self.assertFalse(metric.passed)

    def test_main_prints_failed_suite_and_returns_nonzero(self) -> None:
        report = run_all_benchmarks(iterations=0)
        stdout = io.StringIO()
        with patch("canopy_brain.benchmark_suite.run_all_benchmarks", return_value=report):
            with redirect_stdout(stdout):
                self.assertEqual(main(), 1)

        self.assertEqual(json.loads(stdout.getvalue()), report)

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
