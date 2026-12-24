"""Decide which CI jobs a pull request needs, from the files it changes.

Every rule that matches a file adds its jobs. A file that no rule matches runs
everything, and so does any doubt about what changed. Only pull requests are
narrowed: pushes to main and manual runs always get every job.

`*` also matches `/`. Rules record what the jobs read, not only folder names:
- Swift tests start the Python brain and read protocol/, brain/ and a few scripts.
- A Python test scans every Swift file for permission requests.
- Rust client tests read protocol/ and compare against brain/src when it imports.
"""
from fnmatch import fnmatchcase
import os
import subprocess

JOBS = ("python", "rust", "macos")
RULES = (
    (".github/*", JOBS),
    ("protocol/*", JOBS),
    ("brain/*", ("python", "macos")),
    ("brain/src/*", ("rust",)),
    ("Sources/*", ("python", "macos")),
    ("Tests/*", ("python", "macos")),
    ("Package.swift", ("macos",)),
    ("clients/*", ("rust",)),
    ("scripts/*", ("python",)),
    ("scripts/*.swift", ("macos",)),       # Compiled by smoke-live.py.
    ("scripts/smoke-live.py", ("macos",)),
    ("scripts/bundle.sh", ("macos",)),     # Read by LiveWorkflowTests.
    ("scripts/fixtures/*", ("macos",)),    # Read by WhisperBaseStoreTests.
    ("scripts/check-poster.py", ("macos",)),  # Run by PosterTests in open work.
    ("benchmarks/*", ("python",)),
    ("Resources/*", ("python",)),          # Checked by bundle.sh.
    ("Makefile", ("python",)),
    # No job reads these.
    ("docs/*", ()),
    ("README.md", ()),
    ("website/*", ()),
)


def jobs_for(path):
    matches = [jobs for pattern, jobs in RULES if fnmatchcase(path, pattern)]
    return {job for jobs in matches for job in jobs} if matches else set(JOBS)


def decide(paths):
    """Return {job: first file that needs it, or None}. No files means run everything."""
    if not paths:
        return dict.fromkeys(JOBS, "no changed files found")
    return {job: next((p for p in paths if job in jobs_for(p)), None) for job in JOBS}


def changed_files(head_sha, cwd=None):
    """Files the pull request changes against its real base, or [] when unsure.

    GitHub tests a merge commit: its first parent is the current tip of the base
    branch (main or another pull request's branch), its second is the PR head.
    """
    def git(*args):
        return subprocess.run(("git", *args), cwd=cwd, check=True, capture_output=True).stdout.decode()

    try:
        parents = git("rev-list", "--parents", "-n", "1", "HEAD").split()[1:]
        if len(parents) != 2 or parents[1] != head_sha:
            return []
        # --no-renames lists the old path too, so moving a file out of a folder counts.
        return [p for p in git("diff", "--name-only", "--no-renames", "-z", "HEAD^1", "HEAD").split("\0") if p]
    except (OSError, subprocess.CalledProcessError, UnicodeDecodeError):
        return []


def main():
    event = os.environ["GITHUB_EVENT_NAME"]
    if event == "pull_request":
        reasons = decide(changed_files(os.environ["PR_HEAD_SHA"]))
    else:
        reasons = dict.fromkeys(JOBS, f"{event} runs everything")
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as out:
        for job, reason in reasons.items():
            print(f"{job}={'true' if reason else 'false'}", file=out)
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as out:
        print("| Job | Decision | Because |\n| --- | --- | --- |", file=out)
        for job, reason in reasons.items():
            # A file name is untrusted text; keep it inside one table cell.
            shown = "".join(c for c in reason or "" if c.isprintable() and c not in "`|<>")
            print(f"| {job} | " + (f"run | `{shown}` |" if reason
                                   else "**not run** | no changed file affects it |"), file=out)
    print(reasons)


if __name__ == "__main__":
    main()
