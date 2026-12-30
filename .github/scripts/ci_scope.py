"""Decide which CI jobs a run needs.

Pull request: jobs that the changed files can affect. Two checks are narrower
here than on main: brain-only changes run just the Swift tests that start the
brain, and Windows runs only for files that can behave differently there.

Push to main: each job is compared with the last main commit where that same
job passed. Work skipped by a cancelled or failed run therefore stays due.

Daily run: every job that has not passed on exactly this commit.
Manual run: everything.

Any doubt (unknown file, API or git error, no earlier pass) runs the job.
"""
from fnmatch import fnmatchcase
import json
import os
import subprocess

# Job -> its name in ci.yml, used to find earlier passes. A renamed job has no
# earlier pass, so it simply runs.
JOBS = {
    "python": "Python Brain & E2E Benchmarks (Ubuntu)",
    "rust": "Rust 8-Crate Workspace (ubuntu-latest)",
    "windows": "Rust 8-Crate Workspace (windows-latest)",
    "macos": "macOS Swift 6 App & Runtime Tests",
}
ALL = tuple(JOBS)
# "bridge" is the macOS job limited to these suites. They start the real brain.
BRIDGE = "bridge"
BRIDGE_TESTS = ("AssistantDispatchTests", "SharingSessionTests", "LiveSessionRuntimeTests",
                "ContinuousVisionTests", "ContinuousVisionSessionTests",
                "DocumentBlanknessLoopbackTests", "MotionLoopbackTests", "JoinedMotionTests",
                "WindowUndoRequestTests", "InterruptRedirectTests", "DeferredApprovalBridgeTests")
# Pull requests may omit these expensive stages only when every changed path is
# classified. Main, daily, manual, unknown and error cases always run both.
MACOS_PROTOCOL = "macos_protocol"
MACOS_INSTALLER = "macos_installer"
MACOS_STAGES = (MACOS_PROTOCOL, MACOS_INSTALLER)
PR_SCOPED = "pr_scoped"
PR_PYTHON_ONLY = "pr_python_only"

# Swift bridge tests import these Python test helpers directly or transitively.
# RepositoryGuardTests follows their local imports so this list cannot silently
# become incomplete when a helper adds another dependency.
BRIDGE_TEST_SUPPORT = (
    "brain/tests/composer_resume_loopback.py",
    "brain/tests/document_blankness_loopback.py",
    "brain/tests/record_voice_sharing.py",
    "brain/tests/swift_deferred_loopback.py",
    "brain/tests/test_continuous_vision.py",
    "brain/tests/test_deferred_bridge.py",
    "brain/tests/test_edit_review.py",
    "brain/tests/test_general_act.py",
    "brain/tests/test_live_view.py",
    "brain/tests/test_long_tasks.py",
    "brain/tests/test_lost_receipts.py",
    "brain/tests/test_partial_undo.py",
    "brain/tests/test_subscription_runtime.py",
    "brain/tests/test_voice_movement_interruption.py",
    "brain/tests/test_voice_route.py",
    "brain/tests/test_voice_session.py",
    "brain/tests/window_undo_peer.py",
)

# The first matching rule wins. `*` also matches `/`.
RULES = (
    (".github/workflows/ci.yml", (*ALL, *MACOS_STAGES)),
    (".github/workflows/website.yml", ()),
    (".github/scripts/*", ()),  # Tested by the "Choose checks" job itself.
    (".github/*.md", ()),
    ("protocol/*", ("python", "rust", "macos", MACOS_PROTOCOL)),
    # Swift tests outside the bridge suites reference these paths.
    ("brain/src/canopy_brain/egress/catalog.py", ("python", "macos", *MACOS_STAGES)),
    ("brain/src/canopy_brain/installed_trial.py", ("python", "macos", *MACOS_STAGES)),
    ("brain/src/canopy_brain/screen_reading.py", ("python", "macos", *MACOS_STAGES)),
    ("brain/tests/fixtures/native-reference.json", ("python", "macos")),
    ("brain/tests/fixtures/paragraph-executor.json", ("python", "macos")),
    ("brain/tests/fixtures/target-lookalikes.json", ("python", "macos")),
    ("brain/pyproject.toml", ("python", "macos", *MACOS_STAGES)),
    *((path, ("python", BRIDGE)) for path in BRIDGE_TEST_SUPPORT),
    # Python unittests are PR-only exemptions. On main BRIDGE widens back to a
    # complete, unfiltered macOS run so skipped work remains due until it passes.
    ("brain/tests/*", ("python", BRIDGE, PR_PYTHON_ONLY)),
    ("brain/src/*", ("python", BRIDGE, *MACOS_STAGES)),
    ("brain/*", ("python", BRIDGE, *MACOS_STAGES)),
    ("clients/*.md", ()),
    ("clients/windows/*", ("rust", "windows")),
    ("clients/tests/*", ("rust", "windows")),  # Included by the Windows crate's tests.
    ("clients/core/src/live.rs", ("rust", "windows")),
    ("clients/core/src/recipients.rs", ("rust", "windows")),
    ("clients/core/src/executor/*", ("rust", "windows")),
    ("clients/core/tests/executor.rs", ("rust", "windows")),
    ("clients/linux/src/lib.rs", ("rust", "windows")),  # Leaves out native.rs elsewhere.
    ("clients/*Cargo.*", ("rust", "windows")),
    ("clients/*", ("rust",)),
    # Protocol smoke compiles every BrainClient source. The installer persistence
    # probe compiles every BrainClient and Engine source plus the listed app files.
    ("Sources/CanopyBrainClient/*", ("python", "macos", *MACOS_STAGES)),
    ("Sources/CanopyEngine/*", ("python", "macos", MACOS_INSTALLER)),
    ("Sources/Canopy/Onboarding/OnboardingState.swift", ("python", "macos", MACOS_INSTALLER)),
    ("Sources/Canopy/ConversationHistoryFile.swift", ("python", "macos", MACOS_INSTALLER)),
    ("Sources/Canopy/TaskProgressNote.swift", ("python", "macos", MACOS_INSTALLER)),
    ("Sources/Canopy/AnswerProvenance.swift", ("python", "macos", MACOS_INSTALLER)),
    ("Sources/Canopy/BrainHistory.swift", ("python", "macos", MACOS_INSTALLER)),
    ("Sources/Canopy/ConversationStore.swift", ("python", "macos", MACOS_INSTALLER)),
    ("Sources/Canopy/ConversationMemory.swift", ("python", "macos", MACOS_INSTALLER)),
    ("Sources/Canopy/ConversationTurn.swift", ("python", "macos", MACOS_INSTALLER)),
    ("Sources/*", ("python", "macos")),  # A Python test scans every Swift file.
    ("Tests/*", ("python", "macos")),
    ("Package.swift", ("macos", MACOS_INSTALLER)),
    ("scripts/*.swift", ("python", BRIDGE, MACOS_PROTOCOL)),  # Compiled by smoke-live.py.
    ("scripts/smoke-live.py", ("python", BRIDGE, MACOS_PROTOCOL)),
    ("scripts/bundle.sh", ("python", "macos", MACOS_INSTALLER)),
    ("scripts/installer_readiness.py", ("python", "macos", MACOS_INSTALLER)),
    ("scripts/*-test.sh", ("python", "macos", MACOS_INSTALLER)),
    ("scripts/dmg.sh", ("python", "macos", MACOS_INSTALLER)),
    ("scripts/bundle-stage-runtime.sh", ("python", "macos", MACOS_INSTALLER)),
    ("scripts/canopy-doctor.py", ("python", "macos", MACOS_INSTALLER)),
    ("install.sh", ("macos", MACOS_INSTALLER)),
    ("scripts/check-poster.py", ("python", "macos")),
    ("scripts/fixtures/*", ("python", "macos", MACOS_INSTALLER)),
    ("scripts/*", ("python",)),
    ("benchmarks/mail_journey/*.py", ("python", "macos")),
    ("benchmarks/*", ("python",)),
    ("Resources/*", ("python", "macos", MACOS_INSTALLER)),
    ("Makefile", ("python",)),
    ("docs/*", ()),
    ("README.md", ()),
    ("website/*", ()),
)


def rule_for(path):
    return next((jobs for pattern, jobs in RULES if fnmatchcase(path, pattern)), (*ALL, *MACOS_STAGES))


def on_main(jobs):
    """Main always runs the full macOS suite and tests Rust on both systems."""
    jobs = set(jobs)
    if BRIDGE in jobs:
        jobs = jobs - {BRIDGE} | {"macos"}
    if "rust" in jobs:
        jobs.add("windows")
    return jobs & set(ALL)


def git(*args, cwd=None):
    return subprocess.run(("git", *args), cwd=cwd, check=True, capture_output=True).stdout.decode()


def files_between(old, new, cwd=None):
    # --no-renames lists the old path too, so moving a file out of a folder counts.
    return [p for p in git("diff", "--name-only", "--no-renames", "-z", old, new, cwd=cwd).split("\0") if p]


def pull_request_files(head_sha, cwd=None):
    """Files a pull request changes against its real base, or [] when unsure.

    GitHub tests a merge commit: its first parent is the current tip of the base
    branch (main or another pull request's branch), its second is the PR head.
    """
    try:
        parents = git("rev-list", "--parents", "-n", "1", "HEAD", cwd=cwd).split()[1:]
        if len(parents) != 2 or parents[1] != head_sha:
            return []
        return files_between("HEAD^1", "HEAD", cwd)
    except (OSError, subprocess.CalledProcessError, UnicodeDecodeError):
        return []


def for_pull_request(files):
    """{job or "bridge": reason}. "bridge" is dropped when the full suite runs."""
    if not files:
        return dict.fromkeys((*ALL, *MACOS_STAGES, PR_SCOPED), "could not list the changed files")
    reasons = {PR_SCOPED: "pull request paths were classified"}
    for path in files:
        jobs = rule_for(path)
        if PR_PYTHON_ONLY in jobs:
            jobs = tuple(job for job in jobs if job not in (BRIDGE, PR_PYTHON_ONLY))
        for job in jobs:
            reasons.setdefault(job, path)
    if ({"macos", BRIDGE} & reasons.keys()) and ({"rust", "windows"} & reasons.keys()):
        for stage in MACOS_STAGES:
            reasons.setdefault(stage, "mixed macOS and Rust changes")
    if "macos" in reasons:
        reasons.pop(BRIDGE, None)
    return reasons


def last_passes(api, is_ancestor):
    """{job: newest main commit where that job passed}. Jobs without one are absent."""
    passes = {}
    for run in api("actions/workflows/ci.yml/runs?branch=main&per_page=100")["workflow_runs"]:
        # A fork's pull request can also come from a branch called main.
        if run["event"] not in ("push", "schedule", "workflow_dispatch") or run["head_branch"] != "main":
            continue
        if run["status"] in ("queued", "pending", "requested", "waiting"):
            continue
        done = {job["name"] for job in api(f"actions/runs/{run['id']}/jobs?per_page=100")["jobs"]
                if job["conclusion"] == "success"}  # Not skipped, cancelled or failed.
        new = [job for job, name in JOBS.items() if job not in passes and name in done]
        if new and is_ancestor(run["head_sha"]):
            passes.update(dict.fromkeys(new, run["head_sha"]))
        if len(passes) == len(JOBS):
            break
    return passes


def for_main(head, passes, diff, daily=False):
    """{job: reason} for a push to main or the daily run."""
    reasons = {}
    for job in ALL:
        base = passes.get(job)
        if base is None:
            reasons[job] = "no earlier pass found on main"
        elif base != head:
            if daily:
                reasons[job] = f"main changed since it passed on {base[:8]}"
                continue
            try:
                path = next((p for p in diff(base, head) if job in on_main(rule_for(p))), None)
            except (OSError, subprocess.CalledProcessError, UnicodeDecodeError):
                path = f"could not compare with {base[:8]}"
            if path:
                reasons[job] = path
    return reasons


def github_api(path):
    out = subprocess.run(("gh", "api", f"repos/{os.environ['GITHUB_REPOSITORY']}/{path}"),
                         check=True, capture_output=True, timeout=60).stdout
    return json.loads(out)


def is_ancestor_of_head(sha):
    return subprocess.run(("git", "merge-base", "--is-ancestor", sha, "HEAD"), capture_output=True).returncode == 0


def choose(event, env):
    if event == "pull_request":
        return for_pull_request(pull_request_files(env["PR_HEAD_SHA"]))
    if event in ("push", "schedule"):
        try:
            passes = last_passes(github_api, is_ancestor_of_head)
        except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError) as error:
            return dict.fromkeys(ALL, f"could not read earlier runs ({type(error).__name__})")
        return for_main(env["GITHUB_SHA"], passes, files_between, daily=event == "schedule")
    return dict.fromkeys(ALL, f"{event} runs everything")


def safe_macos_filter(value):
    """Only the audited bridge filter may narrow Swift tests; doubt is full."""
    expected = "|".join(BRIDGE_TESTS)
    return expected if value == expected else ""


def outputs(reasons):
    bridge = BRIDGE in reasons and "macos" not in reasons
    result = {job: "true" if job in reasons else "false" for job in ALL}
    if bridge:
        result["macos"] = "true"
    macos = result["macos"] == "true"
    scoped = PR_SCOPED in reasons
    result["macos_protocol"] = "true" if macos and (not scoped or MACOS_PROTOCOL in reasons) else "false"
    result["macos_installer"] = "true" if macos and (not scoped or MACOS_INSTALLER in reasons) else "false"
    result["macos_filter"] = safe_macos_filter("|".join(BRIDGE_TESTS) if bridge else "")
    return result


def summary(reasons):
    rows = ["| Job | Decision | Because |", "| --- | --- | --- |"]
    for job, name in JOBS.items():
        reason, decision = reasons.get(job), "run"
        if job == "macos" and reason is None and BRIDGE in reasons:
            reason, decision = reasons[BRIDGE], "run bridge tests only"
        # A file name is untrusted text; keep it inside one table cell.
        shown = "".join(c for c in reason or "" if c.isprintable() and c not in "`|<>")
        rows.append(f"| {name} | {decision} | `{shown}` |" if reason
                    else f"| {name} | **not run** | nothing that affects it changed |")
    selected = outputs(reasons)
    if selected["macos"] == "true":
        bridge = bool(selected["macos_filter"])
        rows.extend([
            "", "| macOS stage | Decision | Because |", "| --- | --- | --- |",
            f"| Swift tests | {'run bridge tests only' if bridge else 'run full suite'} | "
            f"`{''.join(c for c in (reasons.get(BRIDGE) if bridge else reasons.get('macos', 'complete non-PR coverage')) if c.isprintable() and c not in '`|<>')}` |",
            "| Product build | run | `selected macOS job always verifies the app product` |",
        ])
        for stage, label in ((MACOS_PROTOCOL, "Protocol smoke"), (MACOS_INSTALLER, "Installer readiness")):
            run = selected[stage] == "true"
            reason = reasons.get(stage, "complete non-PR coverage" if run else "changed paths do not affect this stage")
            shown = "".join(c for c in reason if c.isprintable() and c not in "`|<>")
            rows.append(f"| {label} | {'run' if run else '**not run**'} | `{shown}` |")
    return "\n".join(rows)


def main():
    reasons = choose(os.environ["GITHUB_EVENT_NAME"], os.environ)
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as out:
        for key, value in outputs(reasons).items():
            print(f"{key}={value}", file=out)
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as out:
        print(summary(reasons), file=out)
    print(summary(reasons))


if __name__ == "__main__":
    main()
