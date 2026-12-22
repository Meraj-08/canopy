"""Inspect SwiftPM's LLVM function-entry counters after the isolated fixture selection."""
import json
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
# Match the opening brace of the function body, excluding nested closures.
# The native transport also has a recording implementation in the same file.
BOUNDARIES = {
    "provider": ["BrainConnection.sendEnvelope", "BrainConnection.googleWrittenHint",
                 "ClaudeExternalAgent.sendPrompt", "ClaudeExternalAgent.sendHandoff"],
    "capture": ["LiveScreenCapturer.capture", "WindowFrameStream.start"],
    "action": ["DesktopActionExecutor.execute", "NativeInputDriver.post"],
    "audio": ["AudioCaptureStreamer.attemptAudioOutput"],
    "mcp": ["LocalGoalPort.handle"],
    "control": ["PipWatch.accept", "WindowCaptureScope.axPoint"],
}


def entries(functions, label):
    file, name = label.split(".")
    paths = list((ROOT / "Sources").glob(f"*/{file}.swift"))
    if len(paths) != 1:
        raise ValueError(label)
    path, = paths
    source = path.read_text()
    bodies = list(re.finditer(rf"\bfunc {name}\([^{{}};]*?\{{", source))
    if not bodies:
        raise ValueError(label)
    values = []
    for body in bodies:
        line = source.count("\n", 0, body.end()) + 1
        column = body.end() - source.rfind("\n", 0, body.end()) - 1
        matches = [f["count"] for f in functions if f["filenames"][0] == str(path)
                   and f["regions"][0][:2] == [line, column]]
        if len(matches) != 1 or type(matches[0]) is not int or matches[0] < 0:
            raise ValueError(f"missing or ambiguous counter {label} at {line}:{column}")
        values.append(matches[0])
    return values


def main():
    data, = json.loads(Path(sys.argv[1]).read_bytes())["data"]
    clean = True
    for group, functions in BOUNDARIES.items():
        for function in functions:
            counts = entries(data["functions"], function)
            print(group, function, counts)
            clean &= all(count > 0 if group == "control" else count == 0 for count in counts)
    return 0 if clean else 1


if __name__ == "__main__":
    raise SystemExit(main())
