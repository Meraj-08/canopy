"""Disposable macOS Blender acceptance workflow. No user documents or GUI input."""

from __future__ import annotations

import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile

from .workflows import WorkflowRunner, WorkflowRunReport, WorkflowSpec, WorkflowStep

BLENDER = Path("/Applications/Blender.app/Contents/MacOS/Blender")
STEPS = ("draw", "edit", "correct", "reopen")
RIDGE = WorkflowSpec(
    "creative.ridge", "Draw and correct a mountain ridge",
    "Thicken the line, then correct the misplaced summit and verify the saved curve.",
    ("creative", "local"),
    tuple(WorkflowStep(name, name.capitalize(), f"creative.{name}", {"app": "Blender"},
                       max_retries=0) for name in STEPS),
)


def expected(stage: str) -> dict:
    summit = {"draw": [0, 2], "edit": [2, 3], "correct": [0, 3]}[stage]
    return {
        "points": [[-4, -1], [-2, 1], [-1, 0], summit, [1, 0], [2, 1], [4, -1]],
        "width": 0.05 if stage == "draw" else 0.1,
    }


def _digest(path: Path) -> str:
    if path.is_symlink() or not path.is_file() or not path.stat().st_size:
        raise ValueError("Missing local document")
    return hashlib.sha256(path.read_bytes()).hexdigest()


class _Blender:
    def __init__(self, executable: Path, root: Path):
        self.executable = executable
        self.root = root
        self.previous_hash = ""
        self.index = 0

    def execute(self, step: WorkflowStep) -> tuple[bool, str]:
        if self.index >= len(STEPS) or step != RIDGE.steps[self.index]:
            return False, "Unexpected creative step"
        stage = step.step_id
        prior = STEPS[self.index - 1] if self.index else None
        self.index += 1
        home = str(self.root)
        env = {
            "HOME": home, "CFFIXED_USER_HOME": home, "TMPDIR": home,
            "BLENDER_USER_RESOURCES": home, "XDG_CACHE_HOME": home,
            "PATH": "/usr/bin:/bin",
        }
        try:
            if prior and _digest(self.root / f"{prior}.blend") != self.previous_hash:
                return False, "Saved revision changed before dispatch"
            result = subprocess.run(
                [str(self.executable), "--background", "--factory-startup", "--offline-mode",
                 "--disable-autoexec", "-noaudio", "--threads", "1", "--python-exit-code", "1",
                 "--python", str(Path(__file__).with_name("_blender_ridge.py")), "--", stage],
                cwd=self.root, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL, timeout=90, check=True,
            )
            (line,) = [s for s in result.stdout.splitlines() if s.startswith(b"RIDGE ")]
            observation = json.loads(line[6:])
            revision = "correct" if stage == "reopen" else stage
            digest = _digest(self.root / f"{revision}.blend")
            if stage == "reopen" and digest != self.previous_hash:
                return False, "Reopen modified the document"
            if not isinstance(observation, dict) or observation.keys() != {"before", "after"}:
                return False, "Invalid Blender observation"
            if observation["before"] != (expected(prior) if prior else None):
                return False, "Reopened curve did not match the saved revision"
            if observation["after"] != expected(revision):
                return False, "Curve geometry or width mismatch"
            self.previous_hash = digest
            return True, f"{stage} verified, {revision}.blend sha256={digest}"
        except subprocess.TimeoutExpired:
            return False, "Blender timed out, outcome unknown"
        except subprocess.CalledProcessError as error:
            return False, f"Blender exited with status {error.returncode}"
        except (OSError, ValueError):
            return False, "Missing or invalid Blender document or readback"


def run_creative(executable: Path = BLENDER) -> WorkflowRunReport:
    """Use a trusted Blender executable and a new, disposable local workspace."""
    if sys.platform != "darwin" or not executable.is_absolute() or not executable.is_file():
        raise RuntimeError("Requires a local macOS Blender executable")
    with tempfile.TemporaryDirectory(prefix="canopy-ridge-", dir="/private/tmp") as directory:
        adapter = _Blender(executable, Path(directory))
        return WorkflowRunner(adapter.execute).run(RIDGE, dry_run=False)


if __name__ == "__main__":
    try:
        report = run_creative()
    except RuntimeError as error:
        sys.exit(f"Blocked: {error}")
    for record in report.records:
        print(record.step_id, record.status, record.message)
    sys.exit(0 if report.succeeded else 1)
