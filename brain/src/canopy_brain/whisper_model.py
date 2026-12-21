"""Manage verified private copies of multilingual whisper.cpp models."""

from __future__ import annotations

import argparse
import hashlib
import os
import secrets
import stat
import sys
from contextlib import ExitStack, contextmanager
from dataclasses import dataclass
from pathlib import Path
from typing import BinaryIO, Iterator


@dataclass(frozen=True)
class Model:
    id: str
    revision: str
    filename: str
    size: int
    sha256: str
    helper_type: str

    def matches_metadata(self, metadata: object) -> bool:
        if (not isinstance(metadata, dict) or metadata.get("type") != self.helper_type
                or metadata.get("multilingual") is not True):
            return False
        if self.helper_type != "large":
            return True
        # whisper.cpp reports all Large variants as "large". Distinguish
        # Turbo's four-layer decoder from the full v3 decoder.
        audio, text = metadata.get("audio"), metadata.get("text")
        if not isinstance(audio, dict) or not isinstance(text, dict):
            return False
        shape = (audio.get("layer"), text.get("layer"), metadata.get("mels"), metadata.get("vocab"))
        return all(type(n) is int for n in shape) and shape == (32, 4, 128, 51866)


# Git LFS pins from ggerganov/whisper.cpp. Never accept a path or digest from the wire.
MODEL_ID = "whisper-base"
MODEL_REVISION = "5359861c739e955e79d9a303bcbc70fb988958b1"
BASE = Model(
    MODEL_ID, MODEL_REVISION, "ggml-base.bin", 147_951_465,
    "60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe", "base",
)
SMALL = Model(
    "whisper-small", MODEL_REVISION, "ggml-small.bin", 487_601_967,
    "1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b", "small",
)
TURBO = Model(
    "whisper-large-v3-turbo", MODEL_REVISION, "ggml-large-v3-turbo.bin", 1_624_555_275,
    "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69", "large",
)
MODELS = {model.id: model for model in (BASE, SMALL, TURBO)}


class ModelError(Exception):
    """The requested operation would use an unsafe path or unverified data."""


def _directory() -> Path:
    support = "Library/Application Support/Canopy" if sys.platform == "darwin" else ".local/share/canopy"
    return Path.home() / support / "SpeechModels"


@contextmanager
def _store(*, create: bool, exclusive: bool = True, spec: Model = BASE) -> Iterator[int]:
    """Walk from home without following links. Share the native model lease."""
    import fcntl

    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    home = Path.home()
    if not home.is_absolute():
        raise ModelError("An absolute home directory is required.")
    with ExitStack() as files:
        directory = os.open(home, flags)
        files.callback(os.close, directory)
        for part in _directory().relative_to(home).parts:
            if create:
                try:
                    os.mkdir(part, 0o700, dir_fd=directory)
                except FileExistsError:
                    pass
            directory = os.open(part, flags, dir_fd=directory)
            files.callback(os.close, directory)
            info = os.fstat(directory)
            if info.st_uid != os.getuid() or info.st_mode & 0o022:
                raise ModelError("Unsafe owner or permissions in the support directory.")
        if info.st_mode & 0o077:
            raise ModelError("SpeechModels must be private to your account.")
        # Base predates per-artifact locks. Match Swift ModelDirectory exactly.
        lock = directory
        if spec.id != MODEL_ID:
            name = f".{spec.filename}.lock"
            lock = os.open(name, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK,
                           0o600, dir_fd=directory)
            files.callback(os.close, lock)
            info = os.fstat(lock)
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
                    or info.st_nlink != 1 or info.st_mode & 0o177):
                raise ModelError("Unsafe model lock.")
        mode = fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH
        try:
            fcntl.flock(lock, mode | fcntl.LOCK_NB)
        except BlockingIOError as exc:
            raise ModelError("A speech model is in use or another model operation is running.") from exc
        if lock != directory and not os.path.samestat(
                info, os.stat(name, dir_fd=directory, follow_symlinks=False)):
            raise ModelError("Model lock changed.")
        yield directory


def _regular(path: Path | str, *, directory: int | None = None) -> BinaryIO:
    info = os.stat(path, dir_fd=directory, follow_symlinks=False)
    if not stat.S_ISREG(info.st_mode):
        raise ModelError("Expected a regular model file without links.")
    if directory is not None and (
        info.st_uid != os.getuid() or info.st_nlink != 1 or info.st_mode & 0o177
    ):
        raise ModelError("Unsafe managed model owner, links or permissions.")
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
    stream = os.fdopen(fd, "rb")
    if not os.path.samestat(info, os.fstat(fd)):
        stream.close()
        raise ModelError("Model file changed while opening.")
    return stream


def _read_model(source: BinaryIO, spec: Model) -> Iterator[bytes]:
    if os.fstat(source.fileno()).st_size != spec.size:
        raise ModelError(f"Expected {spec.size} bytes for {spec.filename}.")
    remaining = spec.size
    while remaining:
        chunk = source.read(min(remaining, 1024 * 1024))
        if not chunk:
            raise ModelError("Incomplete model file.")
        yield chunk
        remaining -= len(chunk)
    if source.read(1):
        raise ModelError("Model grew during verification.")


def _verify(source: BinaryIO, spec: Model) -> None:
    before = os.fstat(source.fileno())
    digest = hashlib.sha256()
    for chunk in _read_model(source, spec):
        digest.update(chunk)
    after = os.fstat(source.fileno())
    if before.st_ctime_ns != after.st_ctime_ns or digest.hexdigest() != spec.sha256:
        raise ModelError(f"SHA-256 verification failed for {spec.filename}.")


def _install(source: BinaryIO, directory: int, spec: Model) -> None:
    # Publish by linking only the completed, verified copy. Never replace an
    # existing entry, even if another process creates one during the import.
    tmp = f".import-{secrets.token_hex(16)}"
    fd = os.open(tmp, os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=directory)
    with os.fdopen(fd, "w+b") as out:
        try:
            for chunk in _read_model(source, spec):
                out.write(chunk)
            out.flush()
            os.fsync(fd)
            out.seek(0)
            _verify(out, spec)
            staged = os.stat(tmp, dir_fd=directory, follow_symlinks=False)
            if not os.path.samestat(os.fstat(fd), staged) or staged.st_nlink != 1:
                raise ModelError("Staged model changed during import.")
            os.link(tmp, spec.filename, src_dir_fd=directory, dst_dir_fd=directory, follow_symlinks=False)
        finally:
            current = os.stat(tmp, dir_fd=directory, follow_symlinks=False)
            if os.path.samestat(os.fstat(fd), current):
                os.unlink(tmp, dir_fd=directory)


def _manage(action: str, spec: Model) -> None:
    with (
        _store(create=False, exclusive=action == "remove", spec=spec) as directory,
        _regular(spec.filename, directory=directory) as model,
    ):
        _verify(model, spec)
        current = os.stat(spec.filename, dir_fd=directory, follow_symlinks=False)
        if not os.path.samestat(os.fstat(model.fileno()), current) or current.st_nlink != 1:
            raise ModelError("Managed model changed during verification.")
        if action == "remove":
            os.unlink(spec.filename, dir_fd=directory)
            print(f"Removed {spec.filename}.")
        elif action == "path":
            print(_directory() / spec.filename)
        else:
            print(f"Verified {spec.filename} ({spec.size} bytes, SHA-256 {spec.sha256}).")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model-id", choices=tuple(MODELS), default=MODEL_ID)
    commands = parser.add_subparsers(dest="action", required=True)
    install = commands.add_parser("install", aliases=["import"], help="Verify and copy a local model")
    install.add_argument("source", type=Path, help="Local model file")
    commands.add_parser("status", help="Recheck the installed model size and SHA-256")
    commands.add_parser("path", help="Print the verified CANOPY_WHISPER_MODEL path")
    commands.add_parser("remove", help="Delete only the verified managed copy")
    args = parser.parse_args(argv)
    spec = MODELS[args.model_id]
    if os.name != "posix":
        parser.error("Model management requires macOS or Linux.")
    try:
        if args.action in ("install", "import"):
            with _regular(args.source) as source, _store(create=True, spec=spec) as directory:
                _install(source, directory, spec)
            print(f"Installed {spec.filename}.")
        else:
            _manage(args.action, spec)
        return 0
    except FileNotFoundError:
        error = "Source or home directory missing." if hasattr(args, "source") else f"{spec.filename} is not installed."
    except FileExistsError:
        error = "Destination already exists. Check status before removing the managed copy."
    except ModelError as exc:
        error = str(exc)
    except OSError as exc:
        error = f"Cannot {args.action} {spec.filename} ({exc.strerror})."
    print(error, file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
