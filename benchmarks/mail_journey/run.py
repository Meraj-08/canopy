"""Run from the project Python environment on macOS. No credentials are forwarded."""
import argparse
from collections import Counter
import fcntl
from pathlib import Path
import re
import subprocess
import sys
import tempfile


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--strict", action="store_true", help="fail if any step is not a pass")
    parser.add_argument("--scratch-path", type=Path, help="reuse an isolated SwiftPM scratch directory")
    opts = parser.parse_args()
    root = Path(__file__).resolve().parents[2]
    with open("/private/tmp/canopy-swift.lock", "a") as lock, tempfile.TemporaryDirectory(prefix="canopy-journey-") as tmp:
        fcntl.flock(lock, fcntl.LOCK_EX)
        home = Path(tmp).resolve()
        scratch = opts.scratch_path.resolve() if opts.scratch_path else home / "build"
        env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=str(home), CFFIXED_USER_HOME=str(home),
                   TMPDIR=str(home) + "/", TZ="UTC", LANG="en_US.UTF-8", CANOPY_JOURNEY_ROOT=str(root),
                   CANOPY_JOURNEY_PYTHON=sys.executable, CANOPY_JOURNEY_STRICT=str(int(opts.strict)))
        cmd = ["swift", "test", "--scratch-path", str(scratch), "-j", "1", "--no-parallel",
               "--filter", "MailJourneyBenchmarkTests|MailWorkflowTests/sameCountSwapRequiresFreshReview"]
        session = root / "Sources/Canopy/Session"
        if (session / "LiveSessionController+LocalMemory.swift").is_file():
            cmd.extend(["-Xswiftc", "-DCANOPY_HISTORY_QUERY"])
        if (session / "LiveSessionController+AnswerProvenance.swift").is_file():
            cmd.extend(["-Xswiftc", "-DCANOPY_ANSWER_PROVENANCE"])
        if (session / "LiveSessionController+RestartRecovery.swift").is_file():
            cmd.extend(["-Xswiftc", "-DCANOPY_RESTART_RECOVERY"])
        subprocess.run([sys.executable, "-I", "-B", str(Path(__file__).with_name("fixture.py")), "--controls"],
                       cwd=root, env=env, check=True, timeout=35)
        result = subprocess.run(cmd, cwd=root, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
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
