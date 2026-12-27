import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import ci_scope
from ci_readiness import JOBS as REPORTED_JOBS
from ci_scope import (ALL, BRIDGE, BRIDGE_TESTS, JOBS, choose, files_between, for_main, for_pull_request, last_passes,
                      on_main, outputs, pull_request_files, rule_for, summary)

ROOT = Path(__file__).resolve().parents[2]
CI = (ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
SWIFT, BRAIN, DOCS = "Sources/Canopy/A.swift", "brain/src/canopy_brain/server.py", "docs/a.md"


def pr(*paths):
    return set(for_pull_request(list(paths)))


class PullRequestRuleTests(unittest.TestCase):
    def test_docs_website_and_ci_scripts_need_no_job(self):
        self.assertEqual(pr("README.md", DOCS, "docs/images/a.png", "website/index.html", "website/vercel.json",
                            "clients/README.md", ".github/scripts/ci_scope.py", ".github/workflows/website.yml",
                            ".github/pull_request_template.md"), set())

    def test_doubt_runs_everything(self):
        for paths in ((), ("new-folder/file.txt",), (DOCS, "Package.resolved"), (".gitignore",), ("sources/x.swift",),
                      (".github/workflows/ci.yml",), (".github/workflows/new.yml",), (".github/actions/a/action.yml",)):
            self.assertEqual(pr(*paths), set(ALL), paths)

    def test_each_language(self):
        self.assertEqual(pr(SWIFT), {"python", "macos"})
        self.assertEqual(pr("benchmarks/mail_journey/fixture.py"), {"python", "macos"})
        self.assertEqual(pr("benchmarks/mail_journey/run.py"), {"python", "macos"})
        self.assertEqual(pr(BRAIN), {"python", BRIDGE})
        self.assertEqual(pr("brain/src/canopy_brain/installed_trial.py"), {"python", "macos"})
        self.assertEqual(pr("protocol/secret-text-v1.json"), {"python", "rust", "macos"})
        self.assertEqual(pr("scripts/score-everyday.py"), {"python"})
        self.assertEqual(pr("clients/linux/src/main.rs"), {"rust"})
        for path in ("clients/windows/src/main.rs", "clients/core/src/executor/engine.rs", "clients/Cargo.lock",
                     "clients/core/Cargo.toml"):
            self.assertEqual(pr(path), {"rust", "windows"}, path)

    def test_full_macos_suite_replaces_bridge_tests(self):
        self.assertEqual(pr(BRAIN, SWIFT), {"python", "macos"})
        self.assertEqual(outputs(for_pull_request([BRAIN, SWIFT]))["macos_filter"], "")
        bridge = outputs(for_pull_request([BRAIN]))
        self.assertEqual((bridge["macos"], bridge["macos_filter"]), ("true", "|".join(BRIDGE_TESTS)))
        self.assertIn("bridge tests only", summary(for_pull_request([BRAIN])))

    def test_main_widens_the_two_narrow_pull_request_checks(self):
        self.assertEqual(on_main(rule_for(BRAIN)), {"python", "macos"})
        self.assertEqual(on_main(rule_for("clients/linux/src/main.rs")), {"rust", "windows"})
        self.assertEqual(on_main(rule_for("protocol/a.json")), set(ALL))
        self.assertEqual(on_main(rule_for(DOCS)), set())


class RepositoryGuardTests(unittest.TestCase):
    """If one of these fails, update RULES or BRIDGE_TESTS in ci_scope.py."""

    def test_files_named_by_swift_and_rust_tests_trigger_their_job(self):
        checked = 0
        for job, pattern in (("macos", "Tests/**/*.swift"), ("rust", "clients/**/*.rs")):
            for source in ROOT.glob(pattern):
                if "target" in source.relative_to(ROOT).parts:
                    continue
                for text in re.findall(r'"((?:\.\./)*[\w.-]+(?:/[\w.-]+)+/?)"', source.read_text(encoding="utf-8")):
                    path = re.sub(r"^(\.\./)+", "", text).rstrip("/")
                    where = f"{source.relative_to(ROOT)} names {path}"
                    if (ROOT / path).is_file():
                        checked += 1
                        self.assertIn(job, rule_for(path), where)
                    elif (ROOT / path).is_dir() and job == "macos":
                        checked += 1
                        self.assertTrue({"macos", BRIDGE} & set(rule_for(path + "/file")), where)
        self.assertGreater(checked, 5)

    def test_bridge_tests_are_the_suites_that_start_the_brain(self):
        found = set()
        for source in ROOT.glob("Tests/**/*.swift"):
            text = source.read_text(encoding="utf-8")
            if "CANOPY_TEST_BRAIN_PYTHON" in text and ("brain/src" in text or "brainRoot" in text):
                found.add(source.stem)
                self.assertRegex(text, rf"\b(struct|class) {source.stem}\b")
        self.assertEqual(found, set(BRIDGE_TESTS))

    def test_windows_only_rust_code_runs_on_windows(self):
        for source in ROOT.glob("clients/**/*.rs"):
            path = source.relative_to(ROOT)
            if "target" not in path.parts and re.search(r'cfg.*(\bwindows\b|target_os)', source.read_text("utf-8")):
                self.assertIn("windows", rule_for(path.as_posix()), path)

    def test_workflow_matches_the_script(self):
        jobs = dict(re.findall(r"^  ([\w-]+):\n((?:(?:    .*)?\n)+)", CI.split("\njobs:\n")[1], re.M))
        reporting = jobs.pop("build-readiness")
        self.assertEqual(set(jobs), set(REPORTED_JOBS))
        self.assertEqual(len(jobs), len(JOBS) + 1)
        self.assertIn(f"    needs: [ {', '.join(REPORTED_JOBS)} ]", reporting)
        for key, name in JOBS.items():
            body, = [b for b in jobs.values() if f"    name: {name}\n" in b]
            self.assertIn("    needs: changes\n    if: ${{ !cancelled() && github.event.action != 'closed' && "
                          f"needs.changes.outputs.{key} != 'false' }}}}\n", body)
        self.assertIn("if: ${{ github.event.action != 'closed' }}", jobs["changes"])
        for key in outputs({}):
            self.assertIn(f"      {key}: ${{{{ steps.scope.outputs.{key} }}}}\n", jobs["changes"])
        self.assertNotIn("continue-on-error", CI)


def run(number, sha, event="push", branch="main", status="completed", **conclusions):
    return dict(id=number, head_sha=sha, event=event, head_branch=branch, status=status,
                jobs=[dict(name=JOBS[job], conclusion=value) for job, value in conclusions.items()])


def passes(*runs, ancestors=None):
    """Newest run first, as GitHub returns them."""
    def api(path):
        if "/jobs" in path:
            return {"jobs": next(r["jobs"] for r in runs if f"runs/{r['id']}/" in path)}
        return {"workflow_runs": list(runs)}
    return last_passes(api, lambda sha: ancestors is None or sha in ancestors)


GREEN = dict.fromkeys(ALL, "success")


class LastPassTests(unittest.TestCase):
    def test_cancelled_failed_skipped_and_unfinished_jobs_are_not_passes(self):
        for conclusion in ("cancelled", "failure", "skipped", "timed_out", None):
            found = passes(run(2, "new", **{**GREEN, "macos": conclusion}), run(1, "old", **GREEN))
            self.assertEqual(found, {"python": "new", "rust": "new", "windows": "new", "macos": "old"}, conclusion)

    def test_a_passed_job_counts_even_if_its_run_was_cancelled_or_is_still_going(self):
        found = passes(run(1, "a", status="in_progress", python="success", macos=None))
        self.assertEqual(found, {"python": "a"})

    def test_missing_runs_give_no_pass(self):
        self.assertEqual(passes(), {})
        self.assertEqual(passes(run(1, "a", status="queued")), {})

    def test_only_mains_own_history_counts(self):
        self.assertEqual(passes(run(1, "a", event="pull_request", **GREEN)), {})
        self.assertEqual(passes(run(1, "a", branch="topic", event="workflow_dispatch", **GREEN)), {})
        self.assertEqual(passes(run(2, "gone", **GREEN), run(1, "kept", **GREEN), ancestors={"kept"}),
                         dict.fromkeys(ALL, "kept"))

    def test_daily_and_manual_runs_on_main_count(self):
        for event in ("schedule", "workflow_dispatch"):
            self.assertEqual(passes(run(1, "a", event=event, **GREEN)), dict.fromkeys(ALL, "a"))


class MainTests(unittest.TestCase):
    def test_skipped_work_stays_due_until_it_passes(self):
        # A passed. B changed Swift but its macOS job was cancelled. C is docs only.
        changed = {("A", "C"): [SWIFT, DOCS], ("B", "C"): [DOCS]}
        found = passes(run(2, "B", python="success", macos="cancelled"), run(1, "A", **GREEN))
        self.assertEqual(for_main("C", found, lambda *pair: changed[pair]), {"macos": SWIFT})

    def test_docs_after_a_full_pass_run_nothing(self):
        self.assertEqual(for_main("B", dict.fromkeys(ALL, "A"), lambda *_: [DOCS]), {})

    def test_a_job_without_a_pass_runs(self):
        self.assertEqual(set(for_main("B", {}, lambda *_: [DOCS])), set(ALL))

    def test_git_error_runs_the_job(self):
        def broken(*_):
            raise subprocess.CalledProcessError(128, "git")
        self.assertEqual(set(for_main("B", dict.fromkeys(ALL, "A"), broken)), set(ALL))

    def test_brain_change_runs_the_full_suite_on_main(self):
        reasons = for_main("B", dict.fromkeys(ALL, "A"), lambda *_: [BRAIN])
        self.assertEqual(set(reasons), {"python", "macos"})
        self.assertEqual(outputs(reasons)["macos_filter"], "")

    def test_daily_runs_each_job_that_has_not_passed_on_this_commit(self):
        found = {**dict.fromkeys(ALL, "B"), "windows": "A"}
        self.assertEqual(set(for_main("B", found, None, daily=True)), {"windows"})
        self.assertEqual(set(for_main("C", found, None, daily=True)), set(ALL))
        self.assertEqual(for_main("B", dict.fromkeys(ALL, "B"), None, daily=True), {})

    def test_api_failure_and_manual_runs_do_everything(self):
        for error in (OSError(), subprocess.CalledProcessError(1, "gh"), subprocess.TimeoutExpired("gh", 1),
                      ValueError(), KeyError("workflow_runs")):
            with patch.object(ci_scope, "github_api", side_effect=error):
                for event in ("push", "schedule"):
                    self.assertEqual(set(choose(event, {"GITHUB_SHA": "a"})), set(ALL))
        self.assertEqual(set(choose("workflow_dispatch", {})), set(ALL))


class GitTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.repo = Path(folder.name) / "work"
        self.repo.mkdir()
        self.git("init", "-q", "-b", "main")
        self.commit("Sources/moved.swift", "same content\n")

    def git(self, *args):
        return subprocess.run(
            ("git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false", *args),
            cwd=self.repo, check=True, capture_output=True, text=True).stdout.strip()

    def commit(self, name, text="x\n"):
        path = self.repo / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        self.git("add", "-A")
        self.git("commit", "-qm", name)
        return self.git("rev-parse", "HEAD")

    def merge(self, base, head):
        self.git("checkout", "-q", "--detach", base)
        self.git("merge", "-q", "--no-ff", "-m", "merge", head)

    def test_stacked_pr_is_compared_with_its_own_base(self):
        self.git("checkout", "-qb", "parent")
        self.commit("brain/src/parent.py")
        self.git("checkout", "-qb", "child")
        head = self.commit("docs/हिंदी notes.md")
        self.git("checkout", "-q", "parent")
        self.commit("clients/later.rs")  # The base moved on after the child branched.
        self.merge("parent", head)
        self.assertEqual(pull_request_files(head, self.repo), ["docs/हिंदी notes.md"])

    def test_move_reports_both_paths(self):
        old = self.git("rev-parse", "HEAD")
        (self.repo / "docs").mkdir()
        self.git("mv", "Sources/moved.swift", "docs/moved.md")
        self.git("commit", "-qm", "move")
        self.assertEqual(files_between(old, "HEAD", self.repo), ["Sources/moved.swift", "docs/moved.md"])

    def test_unexpected_checkout_is_doubt(self):
        head = self.git("rev-parse", "HEAD")
        self.assertEqual(pull_request_files(head, self.repo), [])
        self.git("checkout", "-qb", "topic")
        topic = self.commit(DOCS)
        self.merge("main", topic)
        self.assertEqual(pull_request_files(head, self.repo), [])

    def test_website_is_published_only_when_it_changed(self):
        remote = self.repo.parent / "remote.git"
        subprocess.run(("git", "init", "-q", "--bare", remote), check=True)
        self.git("remote", "add", "origin", str(remote))

        def publish():
            subprocess.run(("bash", ROOT / ".github/scripts/publish-website.sh"), cwd=self.repo, check=True,
                           capture_output=True, env={**os.environ, "GIT_CONFIG_GLOBAL": os.devnull})
            return self.git("ls-remote", "origin", "refs/heads/website-live").split()[0]

        self.commit("website/index.html", "one\n")
        first = publish()
        self.commit(SWIFT)
        self.assertEqual(publish(), first)
        self.commit("website/index.html", "two\n")
        second = publish()
        self.assertNotEqual(second, first)
        self.assertEqual(self.git("rev-parse", f"{second}^"), first)
        self.assertEqual(self.git("ls-tree", "-r", "--name-only", second), "website/index.html")
        self.assertEqual(self.git("show", "-s", "--format=%an", second), "t")
        self.git("remote", "set-url", "origin", str(remote) + "-missing")
        with self.assertRaises(subprocess.CalledProcessError):
            publish()


if __name__ == "__main__":
    unittest.main()
