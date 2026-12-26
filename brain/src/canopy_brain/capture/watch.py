"""python -m canopy_brain.capture.watch SCOPE CONDITION [--dwell SECONDS]

Read authorized JSON lines with scope, at (monotonic seconds), frame
{width,height,pixels} and optional pcm. Pixels and PCM16 are base64.
For label detection also supply template (same shape as frame), displays
(DisplayInfo objects) and crops ({display,plane,offset,rotation} objects).
Run a new process when capture geometry or permissions change. EOF or
{"stop":true} revokes the watch. Only sustained alerts go to stdout.
"""
import argparse
import base64
import json
import sys
from dataclasses import asdict

from ..protocol import DisplayInfo
from .displays import DisplayLayout
from .passive import Crop, Monitor, Plane, locate


def plane(data):
    return Plane(data["width"], data["height"], base64.b64decode(data["pixels"], validate=True))


def analyze(monitor, raw):
    sample = json.loads(raw)
    if sample["scope"] != monitor.scope:
        raise PermissionError
    target = None
    if monitor.condition == "label":
        layout = DisplayLayout([DisplayInfo(**d) for d in sample["displays"]])
        crops = [Crop(c["display"], plane(c["plane"]), tuple(c.get("offset", [0, 0])),
                      c.get("rotation", 0)) for c in sample["crops"]]
        target = locate(layout, crops, plane(sample["template"]))
    activity = monitor.feed(sample["scope"], sample["at"], plane(sample["frame"]),
                            pcm=base64.b64decode(sample.get("pcm", ""), validate=True),
                            label_present=target is not None)
    if activity.fired:
        return dict(**asdict(activity), suggestion=target, executable=False)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("scope")
    parser.add_argument("condition", choices=["motion", "still", "label", "speaking_motion"])
    parser.add_argument("--dwell", type=float, default=3)
    args = parser.parse_args()
    monitor = Monitor(args.scope, args.condition, dwell=args.dwell)
    limit = 16 * 1024 * 1024
    try:
        while raw := sys.stdin.buffer.readline(limit + 1):
            if len(raw) > limit:
                raise ValueError
            if len(raw) < 128 and json.loads(raw) == {"stop": True}:
                break
            alert = analyze(monitor, raw)
            del raw
            if alert:
                print(json.dumps(alert, allow_nan=False), flush=True)
    except (ValueError, KeyError, TypeError, PermissionError, OverflowError, RecursionError):
        sys.exit("Watch stopped: invalid or out-of-scope sample")
    finally:
        monitor.stop()


if __name__ == "__main__":
    main()
