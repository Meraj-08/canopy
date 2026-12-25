"""Private, local Claude Code stdio pairing. No Claude process or account access."""

import argparse
import hashlib
import os
from pathlib import Path
import re
import secrets
import stat
import sys


_HOST_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,31}$")


def _token_filename(host: str) -> str:
    if host == "claude-code":
        return "claude-mcp.token"
    return f"{host}-mcp.token"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--host",
        default="claude-code",
        help="Nonsecret host identifier used to keep a separate pairing token per agent",
    )
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--init", action="store_true", help="Create a token once and print only its pairing digest")
    mode.add_argument("--status", action="store_true", help="Probe Canopy without submitting a goal")
    args = parser.parse_args()
    if not _HOST_RE.fullmatch(args.host):
        parser.error("Host identifier must be 1-32 lowercase letters, digits, or hyphens.")
    directory = Path.home() / ".config" / "canopy"
    path = directory / _token_filename(args.host)
    if args.init:
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    if not directory.is_dir():
        parser.error("Missing pairing directory. Run with --init first.")
    info = directory.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o022:
        parser.error("Pairing directory must belong to you and disallow writes by others.")
    if args.init:
        try:
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        except FileExistsError:
            pass  # Reuse the existing identity, even if another process created it.
        else:
            with os.fdopen(fd, "w") as out:
                out.write(secrets.token_hex(32))
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        parser.error("Cannot read the pairing file. Run with --init to create it.")
    with os.fdopen(fd, "rb") as source:
        info = os.fstat(source.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            parser.error("Pairing file must be a private regular file owned by you (mode 600).")
        token = source.read(65)
    if len(token) != 64 or token.strip(b"0123456789abcdef"):
        parser.error("Invalid pairing file.")
    if args.init:
        print(hashlib.sha256(token).hexdigest())
        return

    # Supply the secret only to this stdio server. Ignore the calling project's
    # Python search path, ambient pairing credentials and provider settings.
    src = Path(__file__).resolve().parents[1] / "brain" / "src"
    env = {"HOME": str(Path.home()), "PYTHONPATH": str(src), "CANOPY_MCP_TOKEN": token.decode("ascii")}
    command = [sys.executable, "-P", "-s", "-m", "canopy_brain.cli", "mcp"]
    if args.status:
        command.append("--status")
    os.execve(sys.executable, command, env)


if __name__ == "__main__":
    main()
