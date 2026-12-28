"""Run the release fixtures using the existing Mail journey's isolated Swift launcher."""
import json
import os
import sys

from benchmarks.mail_journey.run import ROOT, run_native


def run(scratch_path, workflow=None, joined_only=False):
    suites = {None: "ReleaseParagraphWorkflowTests|ReleaseWorkflowEvaluationTests|ReleaseStrokeHistoryTests|StoppedWriteTests/stopStrokeClickAndDrawOnce",
              "A": "ReleaseParagraphWorkflowTests", "BC": "ReleaseWorkflowEvaluationTests|ReleaseStrokeHistoryTests|StoppedWriteTests/stopStrokeClickAndDrawOnce"}
    completed = run_native(scratch_path, suites[workflow], jobs=2,
                           environment=dict(CANOPY_RELEASE_ROOT=str(ROOT),
                                            CANOPY_RELEASE_PYTHON=sys.executable,
                                            CANOPY_TEST_BRAIN_PYTHON=os.environ.get("CANOPY_TEST_BRAIN_PYTHON", sys.executable),
                                            CANOPY_RELEASE_JOINED_ONLY=str(int(joined_only))))
    if completed.returncode:
        raise ValueError(completed.stdout)
    prefix = "RELEASE_WORKFLOW "
    return [json.loads(line.removeprefix(prefix)) for line in completed.stdout.splitlines() if line.startswith(prefix)]
