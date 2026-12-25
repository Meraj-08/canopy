import unittest

from ci_readiness import JOBS, report


class ReadinessTests(unittest.TestCase):
    def test_skips_missing_and_narrow_tests_keep_their_own_status(self):
        result = report({
            "changes": {"result": "success", "outputs": {"macos_filter": "BridgeTests"}},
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
