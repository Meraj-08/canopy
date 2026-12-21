"""Offline manager tests with temporary homes and synthetic, non-executable bytes."""

import hashlib
import io
import os
import stat
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from dataclasses import replace
from pathlib import Path
from unittest.mock import patch

from canopy_brain import whisper_model as manager
from canopy_brain.audio.stream import configured_stt
from canopy_brain.audio.stt import LocalWhisperSTT


@unittest.skipUnless(os.name == "posix", "local model management requires POSIX file operations")
class WhisperModelTests(unittest.TestCase):
    data = b"offline fixture"

    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.enterContext(patch.dict(os.environ, {"HOME": str(self.home)}, clear=True))
        base = replace(manager.BASE, size=len(self.data), sha256=hashlib.sha256(self.data).hexdigest())
        self.enterContext(patch.dict(manager.MODELS, {base.id: base}))
        self.source = self.home / "untrusted copy.bin"
        self.source.write_bytes(self.data)
        self.store = manager._directory()
        self.assertTrue(self.store.is_relative_to(self.home))
        self.target = self.store / "ggml-base.bin"

    def cli(self, *args, expected=0):
        stdout, stderr = io.StringIO(), io.StringIO()
        with redirect_stdout(stdout), redirect_stderr(stderr):
            code = manager.main(list(map(str, args)))
        self.assertEqual(code, expected, stderr.getvalue())
        if expected:
            self.assertEqual(stdout.getvalue(), "")
            self.assertTrue(stderr.getvalue())
            return stderr.getvalue()
        self.assertEqual(stderr.getvalue(), "")
        return stdout.getvalue().strip()

    def test_offline_lifecycle_and_runtime_selection_without_execution(self):
        for action in ("status", "path", "remove"):
            self.assertIn("not installed", self.cli(action, expected=1))
            self.assertFalse(self.store.exists())
        self.cli("import", self.source)
        self.assertEqual(self.target.read_bytes(), self.data)
        self.assertEqual(stat.S_IMODE(self.target.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(self.store.stat().st_mode), 0o700)
        self.assertIn(hashlib.sha256(self.data).hexdigest(), self.cli("status"))
        path = self.cli("path")
        self.assertEqual(Path(path), self.target)
        with patch.dict(os.environ, {
            "CANOPY_STT": "local", "CANOPY_WHISPER_MODEL": path, "CANOPY_WHISPER_BIN": "/fixture/whisper-cli",
        }), patch("shutil.which", return_value="/fixture/whisper-cli"):
            stt = configured_stt(local_only=True)
            self.assertIsInstance(stt, LocalWhisperSTT)
            self.assertEqual(stt.model_path, self.target)
            self.assertEqual(stt.binary_path, Path("/fixture/whisper-cli"))
            sibling = self.store / "keep"
            sibling.write_bytes(b"unrelated")
            self.cli("remove")
            self.assertIsNone(configured_stt(local_only=True))
            self.assertEqual(sibling.read_bytes(), b"unrelated")
        self.assertFalse(self.target.exists())
        self.assertEqual(self.source.read_bytes(), self.data)

    def test_selecting_a_model_does_not_replace_or_remove_base(self):
        self.cli("install", self.source)
        data = b"synthetic turbo"
        turbo = replace(manager.TURBO, size=len(data), sha256=hashlib.sha256(data).hexdigest())
        args = ("--model-id", turbo.id)
        with patch.dict(manager.MODELS, {turbo.id: turbo}):
            self.cli(*args, "install", self.source, expected=1)
            self.source.write_bytes(data)
            with manager._store(create=False, exclusive=False):
                self.cli(*args, "install", self.source)
            with manager._store(create=False, exclusive=False, spec=turbo):
                self.assertIn("in use", self.cli(*args, "remove", expected=1))
            self.assertEqual(Path(self.cli(*args, "path")), self.store / "ggml-large-v3-turbo.bin")
            self.cli(*args, "remove")
            self.assertFalse((self.store / turbo.filename).exists())
            self.assertEqual(Path(self.cli("path")), self.target)

    def test_native_artifact_locks_are_private_and_independent(self):
        import fcntl

        self.store.mkdir(parents=True, mode=0o700)
        for spec in (manager.SMALL, manager.TURBO):
            path = self.store / f".{spec.filename}.lock"
            path.symlink_to(self.source)
            with self.assertRaises(OSError), manager._store(create=False, spec=spec):
                self.fail("followed a linked lock")
            path.unlink()
            path.touch(mode=0o600)
            with path.open("r+b") as native:
                fcntl.flock(native, fcntl.LOCK_EX | fcntl.LOCK_NB)
                with self.assertRaises(manager.ModelError), manager._store(create=False, exclusive=False, spec=spec):
                    self.fail("ignored the native writer")
                with manager._store(create=False, spec=manager.BASE):
                    pass
            path.chmod(0o644)
            with self.assertRaises(manager.ModelError), manager._store(create=False, spec=spec):
                self.fail("accepted a shared lock file")

    def test_reject_wrong_size_and_digest_and_clean_staging(self):
        for content in (b"", self.data + b"x", b"x" * len(self.data)):
            self.source.write_bytes(content)
            error = self.cli("install", self.source, expected=1)
            self.assertIn("SHA-256" if len(content) == len(self.data) else "bytes", error)
            self.assertEqual(list(self.store.iterdir()), [])
        self.source.write_bytes(self.data)
        with patch("os.fsync", side_effect=OSError("disk error")):
            self.cli("install", self.source, expected=1)
        self.assertEqual(list(self.store.iterdir()), [])

    def test_refuse_overwrite_and_never_publish_or_delete_unverified_content(self):
        self.cli("install", self.source)
        self.target.write_bytes(b"x" * len(self.data))
        self.cli("install", self.source, expected=1)
        for action in ("status", "path", "remove"):
            self.assertIn("SHA-256", self.cli(action, expected=1))
        self.assertEqual(self.target.read_bytes(), b"x" * len(self.data))
        self.assertEqual(list(self.store.iterdir()), [self.target])

    def test_reject_special_source_and_linked_support_paths(self):
        link = self.home / "linked"
        link.symlink_to(self.source)
        fifo = self.home / "fifo"
        os.mkfifo(fifo)
        for source in (link, fifo, self.home, "https://example.invalid/model"):
            self.cli("install", source, expected=1)
            self.assertFalse(self.store.exists())
        other = self.home / "other"
        other.mkdir()
        self.store.parent.parent.mkdir(parents=True)
        self.store.parent.symlink_to(other, target_is_directory=True)
        self.cli("install", self.source, expected=1)
        self.assertFalse((other / "SpeechModels").exists())

    def test_no_follow_or_delete_for_symlinks_hardlinks_and_special_destinations(self):
        self.store.mkdir(mode=0o700, parents=True)
        for make in (lambda: self.target.symlink_to(self.source), lambda: self.target.hardlink_to(self.source),
                     lambda: os.mkfifo(self.target)):
            make()
            for action in ("status", "path", "remove"):
                self.cli(action, expected=1)
            self.cli("install", self.source, expected=1)
            self.assertEqual(self.source.read_bytes(), self.data)
            self.target.unlink()

    def test_remove_rechecks_identity_after_hashing(self):
        self.cli("install", self.source)
        verify = manager._verify

        def swap(model, spec):
            verify(model, spec)
            self.target.rename(self.store / "old")
            self.target.write_bytes(b"unrelated")

        with patch.object(manager, "_verify", swap):
            self.cli("remove", expected=1)
        self.assertEqual(self.target.read_bytes(), b"unrelated")

    def test_staging_swap_does_not_publish_or_unlink_replacement(self):
        verify = manager._verify

        def swap(model, spec):
            verify(model, spec)
            staged, = self.store.glob(".import-*")
            staged.rename(self.store / "old")
            staged.write_bytes(b"unrelated")

        with patch.object(manager, "_verify", swap):
            self.cli("install", self.source, expected=1)
        self.assertFalse(self.target.exists())
        replacement, = self.store.glob(".import-*")
        self.assertEqual(replacement.read_bytes(), b"unrelated")

    def test_shared_directory_or_executable_model_blocks_use_and_removal(self):
        self.cli("install", self.source)
        for directory_mode, file_mode in ((0o755, 0o600), (0o700, 0o700), (0o700, 0o666)):
            self.store.chmod(directory_mode)
            self.target.chmod(file_mode)
            self.cli("path", expected=1)
            self.cli("remove", expected=1)
            self.assertEqual(self.target.read_bytes(), self.data)

    def test_shared_lease_allows_lookup_and_blocks_removal(self):
        self.cli("install", self.source)
        with manager._store(create=False, exclusive=False):
            self.assertEqual(Path(self.cli("path")), self.target)
            self.assertIn("in use", self.cli("remove", expected=1))
            self.assertTrue(self.target.exists())
        self.cli("remove")
        self.assertTrue(self.source.exists())

    def test_remove_accepts_no_path_or_override(self):
        self.cli("install", self.source)
        for args in (["remove", str(self.source)], ["remove", "--force"],
                     ["install", str(self.source), "--sha256", "0" * 64]):
            with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as raised:
                manager.main(args)
            self.assertEqual(raised.exception.code, 2)
        self.assertEqual(self.source.read_bytes(), self.data)
        self.assertEqual(self.target.read_bytes(), self.data)
