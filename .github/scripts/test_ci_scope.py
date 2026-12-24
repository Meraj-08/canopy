from pathlib import Path
import re
import subprocess
import tempfile
import unittest

from ci_scope import JOBS, changed_files, decide, jobs_for

ROOT = Path(__file__).resolve().parents[2]
ALL = set(JOBS)


def needed(*paths):
    return {job for job, reason in decide(list(paths)).items() if reason}


class RuleTests(unittest.TestCase):
    def test_docs_and_website_need_no_job(self):
        self.assertEqual(needed("README.md", "docs/setup.md", "docs/images/a.png", "website/index.html"), set())

    def test_doubt_runs_everything(self):
        for paths in ((), ("new-folder/file.txt",), ("docs/a.md", "Package.resolved"), (".gitignore",),
                      ("sources/x.swift",), (".github/workflows/ci.yml",), (".github/scripts/ci_scope.py",)):
            self.assertEqual(needed(*paths), ALL, paths)

    def test_shared_files_reach_every_language_that_reads_them(self):
        self.assertEqual(needed("protocol/secret-text-v1.json"), ALL)
        self.assertEqual(needed("brain/src/canopy_brain/safety.py"), ALL)
        self.assertEqual(needed("brain/tests/fixtures/a.json"), {"python", "macos"})
        self.assertEqual(needed("Sources/Canopy/CanopyApp.swift"), {"python", "macos"})
        self.assertEqual(needed("clients/core/src/lib.rs", "docs/a.md"), {"rust"})
        self.assertEqual(needed("scripts/score-everyday.py"), {"python"})

    def test_files_named_by_swift_and_rust_tests_trigger_their_job(self):
        """If this fails, add the named file to RULES for that job."""
        checked = 0
        for job, pattern in (("macos", "Tests/**/*.swift"), ("rust", "clients/**/*.rs")):
            for source in ROOT.glob(pattern):
                if "target" in source.relative_to(ROOT).parts:
                    continue
                for text in re.findall(r'"((?:\.\./)*[\w.-]+(?:/[\w.-]+)+/?)"', source.read_text(encoding="utf-8")):
                    path = re.sub(r"^(\.\./)+", "", text).rstrip("/")
                    if (ROOT / path).exists():
                        checked += 1
                        probe = path + "/file" if (ROOT / path).is_dir() else path
                        self.assertIn(job, jobs_for(probe), f"{source.relative_to(ROOT)} names {path}")
        self.assertGreater(checked, 5)


class ChangedFilesTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.repo = Path(folder.name)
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
        self.assertEqual(changed_files(head, self.repo), ["docs/हिंदी notes.md"])

    def test_move_reports_both_paths(self):
        self.git("checkout", "-qb", "topic")
        (self.repo / "docs").mkdir()
        self.git("mv", "Sources/moved.swift", "docs/moved.md")
        self.git("commit", "-qm", "move")
        head = self.git("rev-parse", "HEAD")
        self.merge("main", head)
        self.assertEqual(changed_files(head, self.repo), ["Sources/moved.swift", "docs/moved.md"])

    def test_unexpected_checkout_is_doubt(self):
        head = self.git("rev-parse", "HEAD")
        self.assertEqual(changed_files(head, self.repo), [])
        self.git("checkout", "-qb", "topic")
        topic = self.commit("docs/a.md")
        self.merge("main", topic)
        self.assertEqual(changed_files(head, self.repo), [])


if __name__ == "__main__":
    unittest.main()
