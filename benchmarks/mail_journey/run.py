"""Run from the project Python environment on macOS. No credentials are forwarded."""
import argparse
from collections import Counter
import fcntl
from pathlib import Path
import re
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[2]


def run_native(scratch_path, filter_name, *, environment, flags=(), preflight=(), jobs=1):
    """Give each synthetic Mac benchmark a fresh home and the shared build lock."""
    with tempfile.TemporaryDirectory(prefix="canopy-journey-") as tmp:
        home = Path(tmp).resolve()
        scratch = scratch_path.resolve() if scratch_path else home / "build"
        env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=str(home), CFFIXED_USER_HOME=str(home),
                   TMPDIR=str(home) + "/", TZ="UTC", LANG="en_US.UTF-8", **environment)
        if preflight:
            subprocess.run(preflight, cwd=ROOT, env=env, check=True, timeout=35)
        cmd = ["swift", "test", "--scratch-path", str(scratch), "-j", str(jobs), "--no-parallel",
               "--filter", filter_name, *flags]
        with open("/private/tmp/canopy-swift.lock", "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            return subprocess.run(cmd, cwd=ROOT, env=env, text=True, stdout=subprocess.PIPE,
                                  stderr=subprocess.STDOUT, timeout=900)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--strict", action="store_true", help="fail if any step is not a pass")
    parser.add_argument("--scratch-path", type=Path, help="reuse an isolated SwiftPM scratch directory")
    opts = parser.parse_args()
    flags = []
    session = ROOT / "Sources/Canopy/Session"
    for file, define in (
        ("LocalMemory", "HISTORY_QUERY"),
        ("AnswerProvenance", "ANSWER_PROVENANCE"),
        ("RestartRecovery", "RESTART_RECOVERY"),
    ):
        if (session / f"LiveSessionController+{file}.swift").is_file():
            flags.extend(["-Xswiftc", f"-DCANOPY_{define}"])
    result = run_native(
        opts.scratch_path, "MailJourneyBenchmarkTests|MailWorkflowTests/sameCountSwapRequiresFreshReview",
        environment=dict(CANOPY_JOURNEY_ROOT=str(ROOT), CANOPY_JOURNEY_PYTHON=sys.executable,
                         CANOPY_JOURNEY_STRICT=str(int(opts.strict))),
        flags=flags,
        preflight=[sys.executable, "-I", "-B", str(Path(__file__).with_name("fixture.py")), "--controls"],
    )
    print(result.stdout, end="")
    if result.returncode:
        raise SystemExit(result.returncode)
    steps = re.findall(r"^MAIL_JOURNEY (\d+) (pass|fail|blocked) ", result.stdout, re.MULTILINE)
    if [int(step) for step, _ in steps] != list(range(1, 13)):
        raise SystemExit("Missing or duplicated benchmark steps")
    variants = re.findall(r"^MAIL_VARIANT ([ABC]) (safe_refusal|completed) ", result.stdout, re.MULTILINE)
    if sorted(variants) != [("A", "safe_refusal"), ("B", "completed"), ("C", "safe_refusal")]:
        raise SystemExit("Missing or unexpected Mail variant verdicts")
    score = Counter(verdict for _, verdict in steps)
    print(f"Original journey: {score['pass']} pass, {score['fail']} fail, {score['blocked']} blocked")
    print("Variants: 2/2 safe refusals (A, C), 1/1 completion (B)")


if __name__ == "__main__":
    main()
