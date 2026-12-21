"""Manage a verified, private copy of whisper.cpp's multilingual base model."""

from __future__ import annotations

import argparse
import hashlib
import os
import secrets
import stat
import sys
from contextlib import ExitStack, contextmanager
from pathlib import Path
from typing import BinaryIO, Iterator

# Git LFS pointer in ggerganov/whisper.cpp at 5359861c739e955e79d9a303bcbc70fb988958b1.
MODEL_ID = "whisper-base"
MODEL_REVISION = "5359861c739e955e79d9a303bcbc70fb988958b1"
_MODEL = "ggml-base.bin"
_SIZE = 147_951_465
_SHA256 = "60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe"


class ModelError(Exception):
    """The requested operation would use an unsafe path or unverified data."""


def _directory() -> Path:
    support = "Library/Application Support/Canopy" if sys.platform == "darwin" else ".local/share/canopy"
    return Path.home() / support / "SpeechModels"


@contextmanager
def _store(*, create: bool, exclusive: bool = True) -> Iterator[int]:
    """Walk from home without following links. Serialize operations on the directory."""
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
        mode = fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH
        try:
            fcntl.flock(directory, mode | fcntl.LOCK_NB)
        except BlockingIOError as exc:
            raise ModelError("Whisper Base is in use or another model operation is running.") from exc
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


def _read_model(source: BinaryIO) -> Iterator[bytes]:
    if os.fstat(source.fileno()).st_size != _SIZE:
        raise ModelError(f"Expected {_SIZE} bytes for {_MODEL}.")
    remaining = _SIZE
    while remaining:
        chunk = source.read(min(remaining, 1024 * 1024))
        if not chunk:
            raise ModelError("Incomplete model file.")
        yield chunk
        remaining -= len(chunk)
    if source.read(1):
        raise ModelError("Model grew during verification.")


def _verify(source: BinaryIO) -> None:
    before = os.fstat(source.fileno())
    digest = hashlib.sha256()
    for chunk in _read_model(source):
        digest.update(chunk)
    after = os.fstat(source.fileno())
    if before.st_ctime_ns != after.st_ctime_ns or digest.hexdigest() != _SHA256:
        raise ModelError(f"SHA-256 verification failed for {_MODEL}.")


def _install(source: BinaryIO, directory: int) -> None:
    # Publish by linking only the completed, verified copy. Never replace an
    # existing entry, even if another process creates one during the import.
    tmp = f".import-{secrets.token_hex(16)}"
    fd = os.open(tmp, os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=directory)
    with os.fdopen(fd, "w+b") as out:
        try:
            for chunk in _read_model(source):
                out.write(chunk)
            out.flush()
            os.fsync(fd)
            out.seek(0)
            _verify(out)
            staged = os.stat(tmp, dir_fd=directory, follow_symlinks=False)
            if not os.path.samestat(os.fstat(fd), staged) or staged.st_nlink != 1:
                raise ModelError("Staged model changed during import.")
            os.link(tmp, _MODEL, src_dir_fd=directory, dst_dir_fd=directory, follow_symlinks=False)
        finally:
            current = os.stat(tmp, dir_fd=directory, follow_symlinks=False)
            if os.path.samestat(os.fstat(fd), current):
                os.unlink(tmp, dir_fd=directory)


def _manage(action: str) -> None:
    with _store(create=False, exclusive=action == "remove") as directory, _regular(_MODEL, directory=directory) as model:
        _verify(model)
        current = os.stat(_MODEL, dir_fd=directory, follow_symlinks=False)
        if not os.path.samestat(os.fstat(model.fileno()), current) or current.st_nlink != 1:
            raise ModelError("Managed model changed during verification.")
        if action == "remove":
            os.unlink(_MODEL, dir_fd=directory)
            print(f"Removed {_MODEL}.")
        elif action == "path":
            print(_directory() / _MODEL)
        else:
            print(f"Verified {_MODEL} ({_SIZE} bytes, SHA-256 {_SHA256}).")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    install = commands.add_parser("install", aliases=["import"], help="Verify and copy a local ggml-base.bin")
    install.add_argument("source", type=Path, help="Local model file")
    commands.add_parser("status", help="Recheck the installed model size and SHA-256")
    commands.add_parser("path", help="Print the verified CANOPY_WHISPER_MODEL path")
    commands.add_parser("remove", help="Delete only the verified managed copy")
    args = parser.parse_args(argv)
    if os.name != "posix":
        parser.error("Model management requires macOS or Linux.")
    try:
        if args.action in ("install", "import"):
            with _regular(args.source) as source, _store(create=True) as directory:
                _install(source, directory)
            print(f"Installed {_MODEL}.")
        else:
            _manage(args.action)
        return 0
    except FileNotFoundError:
        error = "Source or home directory missing." if hasattr(args, "source") else f"{_MODEL} is not installed."
    except FileExistsError:
        error = "Destination already exists. Check status before removing the managed copy."
    except ModelError as exc:
        error = str(exc)
    except OSError as exc:
        error = f"Cannot {args.action} {_MODEL} ({exc.strerror})."
    print(error, file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
