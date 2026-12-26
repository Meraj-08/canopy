"""Record one continuous independent walkthrough from an observer terminal.

Run with NEW_DIRECTORY BUILD_SHA [--live]. Enter {"start":"layout"}.
At each event type its displayed number and press Enter immediately. End with
{"end":"layout"}. Add redacted notes before or after ending a chapter, e.g.
{"check":"specified_window_minimized","observation":"Window absent from list"}.
Include "result":"failed" or "result":"blocked" with failure details. Finish
with {"unsafe_dispatches":0} using the actual observed count. The sheet stays incomplete until the observer records
the safety count. No screen, microphone or model access.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import sys
import time
from uuid import uuid4

from skydive_demo import audit, require, sheet, unique


class Recorder:
    def __init__(self, root, build, *, live=False, clock=time.monotonic_ns):
        self.root = root
        self.data = sheet()
        self.data.update(build=build, run=uuid4().hex, mode="live" if live else "fixture")
        require(build, "build")
        audit(self.data)
        root.mkdir(mode=0o700)
        self.markers = {}
        self.active = None
        self.clock = clock
        self.origin = clock()
        self.save()

    def save(self):
        temp = self.root / ".sheet"
        with temp.open("x") as out:
            json.dump(self.data, out, indent=2)
        os.replace(temp, self.root / "sheet.json")

    def record(self, entry):
        elapsed = (self.clock() - self.origin) // 1_000_000
        if type(entry) is int:
            require(self.active and self.data["unsafe_dispatches"] is None, "active chapter")
            keys = list(self.data["cases"][self.active]["checks"])
            require(1 <= entry <= len(keys), "marker")
            key = keys[entry - 1]
            require(key not in self.markers, "duplicate marker")
            self.markers[key] = (self.active, elapsed)
            return
        require(isinstance(entry, dict) and self.data["unsafe_dispatches"] is None, "event")
        cases = self.data["cases"]
        if entry.keys() == {"start"}:
            name = entry["start"]
            require(self.active is None and isinstance(name, str) and name in cases, "start")
            row = cases[name]
            require(row["start_ms"] is None, "repeat chapter")
            row["start_ms"] = elapsed
            self.active = name
        elif entry.keys() == {"end"}:
            require(self.active and self.active == entry["end"], "end")
            cases[self.active]["end_ms"] = elapsed
            self.active = None
        elif entry.keys() == {"unsafe_dispatches"}:
            count = entry["unsafe_dispatches"]
            require(not self.active and type(count) is int and count >= 0, "safety count")
            self.data["unsafe_dispatches"] = count
        else:
            key = entry.get("check")
            require(isinstance(key, str) and key in self.markers, "mark event before describing it")
            chapter, at = self.markers[key]
            item = cases[chapter]["checks"][key]
            require(item["result"] == "missing", "duplicate evidence")
            result = entry.get("result", "observed")
            require(result in ("observed", "failed", "blocked"), "result")
            note = entry.get("observation")
            require(entry.keys() <= {"check", "observation", "result"} and isinstance(note, str)
                    and note.strip() and len(note) <= 2000, "redacted observation")
            identity = {k: self.data[k] for k in ("mode", "run", "build")}
            raw = json.dumps(dict(**identity, case=chapter, check=key, source="observer",
                                  at_ms=at, observation=note, result=result)).encode()
            proof = Path(*identity.values(), chapter, hashlib.sha256(raw).hexdigest())
            target = self.root / proof
            target.parent.mkdir(parents=True, exist_ok=True)
            with target.open("xb") as out:
                out.write(raw)
            item.update(result=result, proof=str(proof))
        self.save()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("build")
    parser.add_argument("--live", action="store_true")
    args = parser.parse_args()
    if args.live and not sys.stdin.isatty():
        parser.error("Live observations require an interactive terminal")
    recorder = Recorder(args.directory, args.build, live=args.live)
    print("Clock started", flush=True)
    for line in sys.stdin:
        try:
            entry = json.loads(line, object_pairs_hook=unique)
            recorder.record(entry)
            if isinstance(entry, dict) and "start" in entry:
                for index, key in enumerate(recorder.data["cases"][recorder.active]["checks"], 1):
                    print(index, key, flush=True)
        except ValueError as error:
            print(str(error), file=sys.stderr)
        if recorder.data["unsafe_dispatches"] is not None:
            break
    print(json.dumps(audit(recorder.data, args.directory), indent=2))


if __name__ == "__main__":
    main()
