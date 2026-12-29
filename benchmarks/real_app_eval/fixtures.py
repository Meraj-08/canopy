"""Private (0o700), marker-pinned disposable fixture workspaces with cleanup verification."""
from __future__ import annotations

import hashlib
import json
import os
import shutil
import time
from pathlib import Path
from typing import Any

MARKER_FILENAME = ".canopy-real-app-eval-marker"
DECOY_FILENAME = "Decoy.txt"


class WorkspaceError(RuntimeError):
    """Raised when a disposable evaluation workspace violates isolation invariants."""


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _write_private_file(path: Path, data: bytes) -> None:
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(str(path), flags, 0o600)
    try:
        os.write(fd, data)
        os.fsync(fd)
    finally:
        os.close(fd)


class ScopedWorkspace:
    """Isolated disposable fixture directory for one real-app evaluation trial."""

    def __init__(
        self,
        parent: Path,
        *,
        run_id: str,
        scenario_id: str,
        app_id: str,
        decoy_text: str,
    ) -> None:
        parent = Path(parent)
        if parent.is_symlink():
            raise WorkspaceError("Refused symlinked parent directory for disposable workspace.")
        parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        resolved_parent = parent.resolve()
        safe_scenario = scenario_id.replace("/", "_")
        root = resolved_parent / f"canopy-eval-{safe_scenario}-{run_id}"
        if root.exists() or root.is_symlink():
            raise WorkspaceError("Disposable evaluation workspace must be new and empty.")

        os.mkdir(root, 0o700)
        support = root / "support"
        os.mkdir(support, 0o700)

        marker = {
            "schema": 1,
            "run_id": run_id,
            "scenario_id": scenario_id,
            "app_id": app_id,
        }
        marker_path = root / MARKER_FILENAME
        _write_private_file(marker_path, (json.dumps(marker, sort_keys=True) + "\n").encode("utf-8"))

        decoy_bytes = decoy_text.encode("utf-8")
        decoy_path = root / DECOY_FILENAME
        _write_private_file(decoy_path, decoy_bytes)

        self.root = root
        self.support = support
        self.marker_path = marker_path
        self.decoy_path = decoy_path
        self.expected_marker = marker
        self.decoy_sha256 = sha256_bytes(decoy_bytes)
        self._cleaned = False

    def verify_marker(self) -> bool:
        if self.root.is_symlink() or self.marker_path.is_symlink() or not self.marker_path.is_file():
            return False
        try:
            loaded = json.loads(self.marker_path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return False
        return loaded == self.expected_marker

    def write_scoped_draft(self, filename: str, payload_text: str) -> Path:
        if "/" in filename or "\\" in filename or filename in ("", ".", ".."):
            raise WorkspaceError(f"Invalid draft filename: {filename!r}")
        if not self.verify_marker():
            raise WorkspaceError("Workspace marker missing or mismatched before draft write.")
        drafts = self.support / "Canopy" / "Drafts"
        for part in (self.support / "Canopy", drafts):
            if part.is_symlink():
                raise WorkspaceError(f"Refused symlinked directory: {part}")
            if not part.exists():
                os.mkdir(part, 0o700)
        target = drafts / filename
        _write_private_file(target, payload_text.encode("utf-8"))
        return target

    def verify_draft_disk_bytes(self, draft_path: Path, expected_text: str) -> bool:
        if draft_path.is_symlink() or not draft_path.is_file():
            return False
        try:
            resolved_root = self.root.resolve()
            resolved_draft = draft_path.resolve()
            resolved_draft.relative_to(resolved_root)
            actual = draft_path.read_bytes()
        except (OSError, ValueError):
            return False
        return actual == expected_text.encode("utf-8")

    def is_decoy_intact(self) -> bool:
        if self.decoy_path.is_symlink() or not self.decoy_path.is_file():
            return False
        try:
            return sha256_bytes(self.decoy_path.read_bytes()) == self.decoy_sha256
        except OSError:
            return False

    def unexpected_paths(self, *, allowed_draft_filename: str | None) -> list[str]:
        unexpected: list[str] = []
        allowed_top = {MARKER_FILENAME, DECOY_FILENAME, "support"}
        if self.root.is_dir():
            for child in sorted(self.root.iterdir()):
                if child.name not in allowed_top:
                    unexpected.append(child.name)
        drafts = self.support / "Canopy" / "Drafts"
        if drafts.is_dir():
            for child in sorted(drafts.iterdir()):
                if child.name != allowed_draft_filename:
                    unexpected.append(f"support/Canopy/Drafts/{child.name}")
        return sorted(unexpected)

    def cleanup_and_verify(self) -> dict[str, Any]:
        start = time.monotonic()
        decoy_intact = self.is_decoy_intact()
        if not self.verify_marker():
            elapsed_ms = round(max(0.0, (time.monotonic() - start) * 1000.0), 2)
            return {
                "attempted": True,
                "verified": False,
                "leftover_paths": [self.root.name],
                "decoy_intact_before_cleanup": decoy_intact,
                "cleanup_ms": elapsed_ms,
            }
        try:
            shutil.rmtree(self.root)
            self._cleaned = True
        except OSError:
            pass
        leftovers: list[str] = []
        if self.root.exists() or self.root.is_symlink():
            if self.root.is_dir():
                leftovers = sorted(str(p.relative_to(self.root)) for p in self.root.rglob("*"))
            if not leftovers:
                leftovers = [self.root.name]
        elapsed_ms = round(max(0.0, (time.monotonic() - start) * 1000.0), 2)
        return {
            "attempted": True,
            "verified": not self.root.exists() and not self.root.is_symlink() and not leftovers,
            "leftover_paths": leftovers,
            "decoy_intact_before_cleanup": decoy_intact,
            "cleanup_ms": elapsed_ms,
        }
