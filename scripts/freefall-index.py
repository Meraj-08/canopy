"""Build a local, searchable source map from a pinned Freefall Git revision.

Reads Git objects without checking out, importing or executing upstream code.
"""
import argparse
import ast
import collections
import json
import pathlib
import re
import subprocess
import urllib.parse

REVISION = "9f629e494186bab87a19731037c3d03981a15d91"
BASE = "https://github.com/walidboulanouar/freefall/blob/" + REVISION + "/"
ROOT = pathlib.Path(__file__).resolve().parents[1]
CODE = {".py", ".rs", ".swift"}
DECLARATION = {
    ".swift": re.compile(r"^\s*(?:(?:@\w+|public|open|private|fileprivate|internal|final|static|class|nonisolated|mutating|indirect|override|distributed|required|convenience)\s+)*(?:func|struct|class|enum|actor|protocol|extension|typealias)\s+([\w.]+)"),
    ".rs": re.compile(r"^\s*(?:pub(?:\([^)]*\))?\s+)?(?:(?:async|unsafe|const|extern)\s+)*(?:fn|struct|enum|trait|mod|type)\s+(\w+)"),
    ".sh": re.compile(r"^(?:function\s+)?([\w-]+)\s*\(\s*\)\s*\{"),
}


def git(root, *args):
    return subprocess.check_output(["git", "-C", str(root), *args])


def blobs(root):
    records = git(root, "ls-tree", "-rz", REVISION).split(b"\0")
    entries = []
    for record in records:
        if not record:
            continue
        info, name = record.split(b"\t", 1)
        _, kind, oid = info.split()
        if kind != b"blob":
            raise ValueError("Unexpected non-file entry")
        entries.append((name.decode(), oid))
    data = subprocess.check_output(["git", "-C", str(root), "cat-file", "--batch"],
                                   input=b"".join(oid + b"\n" for _, oid in entries))
    offset = 0
    for name, oid in entries:
        end = data.index(b"\n", offset)
        actual, kind, size = data[offset:end].split()
        if actual != oid or kind != b"blob":
            raise ValueError(name)
        offset = end + 1
        yield name, data[offset:offset + int(size)]
        offset += int(size) + 1


def symbols(path, text):
    if path.suffix == ".py":
        tree = ast.parse(text, filename=str(path))
        definitions = (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)
        return sorted([[node.lineno, node.name] for node in ast.walk(tree) if isinstance(node, definitions)])
    pattern = DECLARATION.get(path.suffix)
    if not pattern:
        return []
    return [[number, match.group(1)] for number, line in enumerate(text.split("\n"), 1)
            if (match := pattern.match(line))]


def classify(path):
    parts = {s.lower() for s in path.parts[:-1]}
    if path.suffix not in CODE:
        return "Other"
    if "tests" in parts:
        return "Tests"
    if parts.intersection({"src", "sources"}):
        return "Implementation"
    return "Support"


def build(root):
    files = []
    for name, blob in blobs(root):
        path = pathlib.PurePosixPath(name)
        text = None if b"\0" in blob else blob.decode("utf-8")
        if name == "protocol/freefall-protocol.v1.json":
            schema = json.loads(text)
            events = schema["$defs"]["Envelope"]["properties"]["type"]["enum"]
        files.append(dict(path=name, group=classify(path), size=len(blob),
                          lines=None if text is None else len(blob.splitlines()),
                          url=BASE + urllib.parse.quote(name), symbols=symbols(path, text) if text else []))
    counts = collections.Counter(row["group"] for row in files)
    assert counts == {"Implementation": 259, "Tests": 264, "Support": 14, "Other": 140}, counts
    for group, total in [("Implementation", 68362), ("Tests", 49131)]:
        assert sum(f["lines"] for f in files if f["group"] == group) == total
    return dict(files=files, events=events, revision=REVISION)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("repo", type=pathlib.Path)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    result = build(args.repo)
    template = (ROOT / "scripts/freefall-index.template.html").read_text()
    payload = json.dumps(result, ensure_ascii=False, separators=(",", ":")).replace("<", "\\u003c")
    page = template.replace("/*INDEX*/", payload)
    output = ROOT / "docs/freefall-index.html"
    if args.check:
        if output.read_text() != page:
            raise SystemExit("Freefall index is out of date")
    else:
        output.write_text(page)
    print(len(result["files"]), "files,", sum(len(f["symbols"]) for f in result["files"]),
          "declarations,", len(result["events"]), "protocol events")


if __name__ == "__main__":
    main()
