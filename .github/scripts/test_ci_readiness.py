import unittest

from ci_readiness import JOBS, report
from ci_scope import BRIDGE_TESTS


class ReadinessTests(unittest.TestCase):
    def test_skips_missing_and_narrow_tests_keep_their_own_status(self):
        result = report({
            "changes": {"result": "success", "outputs": {"macos_filter": "|".join(BRIDGE_TESTS)}},
            "python-brain": {"result": "failure"},
            "rust-ubuntu": {"result": "skipped"},
            "macos-swift6": {"result": "success"},
        })
        self.assertFalse(result["ready"])
        self.assertEqual([(row["result"], row["coverage"]) for row in result["jobs"]], [
            ("success", "full"), ("failure", "none"), ("skipped", "none"),
            ("missing", "none"), ("success", "bridge-only"),
        ])

    def test_full_evidence(self):
        self.assertTrue(report({job: {"result": "success"} for job in JOBS})["ready"])

    def test_scoped_macos_stages_are_not_reported_as_full(self):
        needs = {job: {"result": "success"} for job in JOBS}
        cases = (
            ({"macos_protocol": "false", "macos_installer": "false"}, "swift-tests+product-build"),
            ({"macos_protocol": "true", "macos_installer": "false"},
             "swift-tests+product-build+protocol"),
            ({"macos_protocol": "false", "macos_installer": "true"},
             "swift-tests+product-build+installer"),
        )
        for outputs, coverage in cases:
            with self.subTest(outputs=outputs):
                result = report({**needs, "changes": {"result": "success", "outputs": outputs}})
                self.assertFalse(result["ready"])
                macos = next(row for row in result["jobs"] if row["job"] == "macos-swift6")
                self.assertEqual(macos["coverage"], coverage)

    def test_malformed_filter_reports_the_full_suite_fallback(self):
        needs = {job: {"result": "success"} for job in JOBS}
        result = report({**needs, "changes": {"result": "success", "outputs": {
            "macos_filter": "NoTests", "macos_protocol": "true", "macos_installer": "true",
        }}})
        self.assertTrue(result["ready"])
        self.assertEqual(result["jobs"][-1]["coverage"], "full")
