"""Run the release fixtures using the existing Mail journey's isolated Swift launcher."""
import json
import sys

from benchmarks.mail_journey.run import ROOT, run_native


def run(scratch_path, workflow=None):
    suites = {None: "ReleaseParagraphWorkflowTests|ReleaseWorkflowEvaluationTests",
              "A": "ReleaseParagraphWorkflowTests", "BC": "ReleaseWorkflowEvaluationTests"}
    completed = run_native(scratch_path, suites[workflow], jobs=2,
                           environment=dict(CANOPY_RELEASE_ROOT=str(ROOT),
                                            CANOPY_RELEASE_PYTHON=sys.executable))
    if completed.returncode:
        raise ValueError(completed.stdout)
    prefix = "RELEASE_WORKFLOW "
    return [json.loads(line.removeprefix(prefix)) for line in completed.stdout.splitlines() if line.startswith(prefix)]
