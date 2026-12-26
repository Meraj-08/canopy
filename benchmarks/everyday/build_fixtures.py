"""Deterministically build disposable everyday-benchmark fixtures (no network, fixed bytes)."""
import argparse
import hashlib
import json
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parent
REPO_ROOT = ROOT.parents[1]
SCRIPTS_DIR = REPO_ROOT / "scripts"
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

from everyday_fixtures import FILES, inventory, read, reset  # noqa: E402

TASKS_CSV = ROOT / "tasks.csv"
CONTROLS_CSV = ROOT / "controls.csv"

TASK_SUBDIRS = {
    "F1": "finder/F1",
    "F2": "finder/F2",
    "F3": "finder/F3",
    "T1": "textedit/T1",
    "T2": "textedit/T2",
    "S1": "safari/S1",
    "S2": "safari/S2",
    "S3": "safari/S3",
    "P1": "preview/P1",
    "P2": "preview/P2",
}


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def expected_inventory() -> dict[str, str | None]:
    """Return the complete expected relative path -> sha256 (or None for dirs) inventory."""
    expected: dict[str, str | None] = {}
    for task_id, subdir in TASK_SUBDIRS.items():
        expected[subdir] = None
        for parent in Path(subdir).parents:
            if parent != Path("."):
                expected[str(parent)] = None
        for rel_path, digest_or_none in inventory(task_id).items():
            expected[f"{subdir}/{rel_path}"] = digest_or_none
    return expected


def build_fixtures(output_dir: Path) -> dict:
    if output_dir.is_symlink():
        raise ValueError(f"Refusing symlink output directory: {output_dir}")
    if output_dir.exists():
        if not output_dir.is_dir():
            raise FileExistsError(f"Output path exists and is not a directory: {output_dir}")
        if any(output_dir.iterdir()):
            raise FileExistsError(f"Refusing non-empty output directory: {output_dir}")
    else:
        output_dir.mkdir(mode=0o700, parents=True)

    for task_id, subdir in TASK_SUBDIRS.items():
        task_dir = output_dir / subdir
        task_dir.parent.mkdir(parents=True, exist_ok=True)
        reset(task_dir, task_id)

    files_manifest: dict[str, str] = {}
    empty_dirs: list[str] = []
    for task_id, subdir in TASK_SUBDIRS.items():
        for rel_path, data in FILES[task_id].items():
            full_rel = f"{subdir}/{rel_path}"
            if data is None:
                empty_dirs.append(full_rel)
            else:
                files_manifest[full_rel] = sha256_bytes(data)

    manifest = {
        "schema": "everyday-fixtures.v1",
        "tasks_sha256": sha256_bytes(TASKS_CSV.read_bytes()),
        "controls_sha256": sha256_bytes(CONTROLS_CSV.read_bytes()),
        "empty_dirs": sorted(empty_dirs),
        "files": dict(sorted(files_manifest.items())),
    }
    (output_dir / "manifest.json").write_text(
        json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )
    return manifest


def verify_fixtures(output_dir: Path) -> bool:
    if output_dir.is_symlink() or not output_dir.is_dir():
        return False
    manifest_path = output_dir / "manifest.json"
    if manifest_path.is_symlink() or not manifest_path.is_file():
        return False
    try:
        manifest_bytes = manifest_path.read_bytes()
        manifest = json.loads(manifest_bytes.decode("utf-8"))
        actual = read(output_dir)
    except (OSError, UnicodeDecodeError, ValueError):
        return False

    expected = expected_inventory()
    expected["manifest.json"] = sha256_bytes(manifest_bytes)
    if actual != expected:
        return False

    expected_files = {k: v for k, v in expected.items() if v is not None and k != "manifest.json"}
    expected_empty = sorted(
        f"{subdir}/{rel}"
        for task_id, subdir in TASK_SUBDIRS.items()
        for rel, data in FILES[task_id].items()
        if data is None
    )
    return (
        manifest.get("schema") == "everyday-fixtures.v1"
        and manifest.get("tasks_sha256") == sha256_bytes(TASKS_CSV.read_bytes())
        and manifest.get("controls_sha256") == sha256_bytes(CONTROLS_CSV.read_bytes())
        and manifest.get("empty_dirs") == expected_empty
        and manifest.get("files") == expected_files
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True, help="Empty or new directory for disposable fixtures")
    parser.add_argument("--verify", action="store_true", help="Verify existing fixtures instead of writing")
    args = parser.parse_args()
    if args.verify:
        ok = verify_fixtures(args.output)
        print("OK" if ok else "MISMATCH")
        return 0 if ok else 1
    manifest = build_fixtures(args.output)
    print(json.dumps(manifest, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
