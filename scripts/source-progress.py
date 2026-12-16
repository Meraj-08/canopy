"""Measure committed Swift source and PR-size progress without counting fixtures."""
import argparse
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]
PROJECT_GOAL = 300_000
CHANGE_GOAL = 20_000


def git(*args):
    return subprocess.check_output(["git", "-C", str(ROOT), *args])


def resolve(ref):
    return git("rev-parse", "--verify", "--end-of-options", ref + "^{commit}").decode().strip()


def totals(ref):
    counts = {}
    for path in git("ls-tree", "-rz", "--name-only", ref, "--", "Sources").decode().split("\0"):
        if not path.endswith(".swift"):
            continue
        parts = Path(path).parts
        if any(part.lower() in {"generated", "vendor", "third_party", "fixtures"} for part in parts):
            continue
        module = parts[1]
        size = len(git("show", ref + ":" + path).splitlines())
        counts[module] = counts.get(module, 0) + size
    return counts


def report(base, head):
    revision = resolve(head)
    ancestor = git("merge-base", resolve(base), revision).decode().strip()
    before = totals(ancestor)
    after = totals(revision)
    total = sum(after.values())
    growth = total - sum(before.values())
    return {
        "base": ancestor, "head": revision,
        "swift_source_lines": total, "net_new_lines": growth,
        "project_remaining": max(0, PROJECT_GOAL - total),
        "change_remaining": max(0, CHANGE_GOAL - growth),
        "modules": {
            key: {"lines": after.get(key, 0), "net": after.get(key, 0) - before.get(key, 0)}
            for key in sorted(before.keys() | after.keys())
        }
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("base", help="Target branch or starting revision")
    parser.add_argument("--head", default="HEAD")
    parser.add_argument("--require-minimum", action="store_true",
                        help="Fail when net growth from the merge base is below 20,000")
    args = parser.parse_args()
    result = report(args.base, args.head)
    print(json.dumps(result, indent=2))
    if args.require_minimum and result["change_remaining"]:
        raise SystemExit(1)
