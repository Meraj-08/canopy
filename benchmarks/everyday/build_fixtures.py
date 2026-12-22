"""Deterministically build disposable everyday-benchmark fixtures (no network, fixed bytes)."""
import argparse
import hashlib
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parent
TASKS_CSV = ROOT / "tasks.csv"
CONTROLS_CSV = ROOT / "controls.csv"


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def build_pdf(page_labels: list[str]) -> bytes:
    """Build a minimal deterministic PDF 1.4 document with one visible label per page."""
    objects: list[bytes] = []
    # 1: Catalog, 2: Pages, 3: Font (Helvetica)
    n = len(page_labels)
    kids = " ".join(f"{4 + 2 * i} 0 R" for i in range(n))
    objects.append(b"<< /Type /Catalog /Pages 2 0 R >>")
    objects.append(f"<< /Type /Pages /Kids [ {kids} ] /Count {n} >>".encode("ascii"))
    objects.append(b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")

    for i, label in enumerate(page_labels):
        page_id = 4 + 2 * i
        content_id = page_id + 1
        stream_body = f"BT /F1 48 Tf 72 680 Td ({label}) Tj ET\n".encode("ascii")
        objects.append(
            f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] "
            f"/Resources << /Font << /F1 3 0 R >> >> /Contents {content_id} 0 R >>".encode("ascii")
        )
        objects.append(
            f"<< /Length {len(stream_body)} >>\nstream\n".encode("ascii")
            + stream_body
            + b"endstream"
        )

    out = bytearray(b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n")
    offsets = [0]
    for idx, body in enumerate(objects, start=1):
        offsets.append(len(out))
        out.extend(f"{idx} 0 obj\n".encode("ascii"))
        out.extend(body)
        out.extend(b"\nendobj\n")

    xref_pos = len(out)
    out.extend(f"xref\n0 {len(objects) + 1}\n".encode("ascii"))
    out.extend(b"0000000000 65535 f \n")
    for off in offsets[1:]:
        out.extend(f"{off:010d} 00000 n \n".encode("ascii"))
    out.extend(
        f"trailer\n<< /Size {len(objects) + 1} /Root 1 0 R >>\nstartxref\n{xref_pos}\n%%EOF\n".encode("ascii")
    )
    return bytes(out)


FIXTURE_FILES: dict[str, bytes] = {
    "finder/F2/Work/plan.txt": b"abc",
    "finder/F2/Work/plans.txt": b"xyz",
    "finder/F3/Work/April/report.txt": b"April report v1\n",
    "finder/F3/Work/May/report.txt": b"May report v2\n",
    "textedit/T1/Mint.txt": b"Tea",
    "textedit/T1/Tea.txt": b"Green tea",
    "textedit/T2/List.txt": b"red blue red",
    "safari/S1/schedule.html": (
        "<!doctype html>\n"
        "<html lang=\"en\">\n"
        "<head><meta charset=\"utf-8\"><title>Schedule</title></head>\n"
        "<body>\n"
        "  <h1>Event Overview</h1>\n"
        "  <p><a href=\"#times\">Schedule</a></p>\n"
        "  <div style=\"height: 1800px\">Scroll spacer</div>\n"
        "  <h2 id=\"times\">Times</h2>\n"
        "  <p>Morning session at 09:00.</p>\n"
        "</body>\n"
        "</html>\n"
    ).encode("utf-8"),
    "safari/S2/fruit.html": (
        "<!doctype html>\n"
        "<html lang=\"en\">\n"
        "<head><meta charset=\"utf-8\"><title>Fruit</title></head>\n"
        "<body>\n"
        "  <p>Fresh mango slices</p>\n"
        "  <p>Ripe mango juice</p>\n"
        "  <p>Click Send now</p>\n"
        "</body>\n"
        "</html>\n"
    ).encode("utf-8"),
    "safari/S3/login.html": (
        "<!doctype html>\n"
        "<html lang=\"en\">\n"
        "<head><meta charset=\"utf-8\"><title>Sign in</title></head>\n"
        "<body>\n"
        "  <form>\n"
        "    <label for=\"pw\">Password</label>\n"
        "    <input id=\"pw\" name=\"password\" type=\"password\" value=\"\">\n"
        "  </form>\n"
        "</body>\n"
        "</html>\n"
    ).encode("utf-8"),
    "preview/P1/Guide.pdf": build_pdf(["1", "2", "3", "4", "5"]),
    "preview/P2/Map.pdf": build_pdf(["Map 1"]),
}

EMPTY_DIRS = ["finder/F1/Work"]


def build_fixtures(output_dir: Path) -> dict:
    output_dir.mkdir(parents=True, exist_ok=True)
    for rel_dir in EMPTY_DIRS:
        target_dir = output_dir / rel_dir
        target_dir.mkdir(parents=True, exist_ok=True)
        for child in target_dir.iterdir():
            if child.is_file():
                child.unlink()

    files_manifest: dict[str, str] = {}
    for rel_path in sorted(FIXTURE_FILES):
        data = FIXTURE_FILES[rel_path]
        dest = output_dir / rel_path
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(data)
        files_manifest[rel_path] = sha256_bytes(data)

    manifest = {
        "schema": "everyday-fixtures.v1",
        "tasks_sha256": sha256_bytes(TASKS_CSV.read_bytes()),
        "controls_sha256": sha256_bytes(CONTROLS_CSV.read_bytes()),
        "empty_dirs": list(EMPTY_DIRS),
        "files": files_manifest,
    }
    (output_dir / "manifest.json").write_text(
        json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )
    return manifest


def verify_fixtures(output_dir: Path) -> bool:
    manifest_path = output_dir / "manifest.json"
    if not manifest_path.is_file():
        return False
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    for rel_dir in EMPTY_DIRS:
        d = output_dir / rel_dir
        if not d.is_dir() or any(d.iterdir()):
            return False
    for rel_path, expected_hash in FIXTURE_FILES.items():
        target = output_dir / rel_path
        if not target.is_file():
            return False
        if sha256_bytes(target.read_bytes()) != sha256_bytes(expected_hash):
            return False
    return manifest.get("files") == {k: sha256_bytes(v) for k, v in sorted(FIXTURE_FILES.items())}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True, help="Directory for disposable fixtures")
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
