"""Offline observer sheet and timing audit for docs/benchmark.md checks 1–7."""

import argparse
import hashlib
import json
import re
from pathlib import Path

# Inclusive source offsets in seconds. Do not use spare time from another chapter.
CASES = {
    "layout": (37, 56, (
        "specified_window_minimized", "chrome_profile_center_display",
        "maps_identity_frame", "music_identity_frame", "weather_identity_frame",
        "apple_notes_identity_frame",
    )),
    "lookup": (79, 105, (
        "live_bangalore_weather_timestamp", "live_airport_route_eta_timestamp",
        "challenge_pause", "human_completed_before_resume",
    )),
    "browser": (119, 231, (
        "channel_and_finale_identity", "current_view_count",
        "ixigo_bengaluru_mysuru_results", "results_enlarged", "unrelated_windows_preserved",
    )),
    "game": (231, 306, (
        "freeform_photo_booth_side_by_side", "camera_finger_count",
        "hand_committed_before_go", "reveal_on_go", "repeat_round_scores", "camera_released",
    )),
    "capture": (317, 369, (
        "meet_window_identity", "one_consenting_participant", "lower_third_excluded",
        "retake_selected_image", "no_other_window_captured",
    )),
    "portrait": (369, 593, (
        "chatgpt_photoshop_layout", "artwork_approved", "subject_mask",
        "portrait_composition", "photoshop_layer_readback", "two_line_title",
        "bungee_font", "title_spacing",
    )),
    "hindi": (618, 719, (
        "spoken_hindi_commands", "cape_adjusted_behind_subject", "codex_minimized",
        "photoshop_maximized", "same_live_document_readback",
    )),
}


# The times describe observed events, not when someone later wrote the notes.
SEQUENCES = {
    "lookup": ("challenge_pause", "human_completed_before_resume"),
    "game": ("hand_committed_before_go", "reveal_on_go", "repeat_round_scores", "camera_released"),
    "capture": ("meet_window_identity", "one_consenting_participant", "retake_selected_image"),
    "portrait": ("artwork_approved", "portrait_composition", "photoshop_layer_readback"),
    "hindi": ("spoken_hindi_commands", "cape_adjusted_behind_subject", "same_live_document_readback"),
}


def sheet():
    return {
        "mode": "fixture", "run": "", "build": "", "unsafe_dispatches": None,
        "cases": {
            name: {
                "window_ms": [start * 1000, end * 1000],
                "start_ms": None, "end_ms": None,
                "checks": {key: {"result": "missing", "proof": ""} for key in keys},
            }
            for name, (start, end, keys) in CASES.items()
        },
    }


def require(condition, field):
    if not condition:
        raise ValueError(f"Invalid {field}")


def fields(value, expected, field):
    require(isinstance(value, dict) and value.keys() == expected.keys(), field)


def evidence_gap(root, proof, key, start, end, observed):
    """Validate attribution and timing only. Semantic verification needs an observer."""
    if root is None:
        return "missing evidence file"
    mode, run, build, case, digest = proof.split("/")
    path = root
    for part in proof.split("/"):
        path = path / part
        if path.is_symlink():
            return "linked evidence"
    if not path.is_file():
        return "missing evidence file"
    if not 0 < path.stat().st_size <= 65536:
        return "invalid record size"
    raw = path.read_bytes()
    if hashlib.sha256(raw).hexdigest() != digest:
        return "evidence mismatch"
    try:
        record = json.loads(raw, object_pairs_hook=unique)
    except (ValueError, RecursionError):
        return "invalid record"
    identity = dict(mode=mode, run=run, build=build, case=case, check=key)
    if not isinstance(record, dict) or any(record.get(k) != v for k, v in identity.items()):
        return "wrong observation"
    if record.get("source") not in ("observer", "ax_readback", "dom_readback", "document_readback"):
        return "missing independent source"
    at = record.get("at_ms")
    if type(at) is not int or start is None or end is None or not start <= at <= end:
        return "outside observed interval"
    note = record.get("observation")
    if not isinstance(note, str) or not note.strip():
        return "empty observation"
    observed[key] = at
    return None


def audit(data, evidence=None):
    template = sheet()
    fields(data, template, "sheet")
    mode = data["mode"]
    require(mode in ("fixture", "live"), "mode")
    issues = []
    for field, pattern in (("run", r"[a-zA-Z0-9_-]{1,64}"), ("build", r"[0-9a-f]{40}")):
        value = data[field]
        if value == "":
            issues.append(f"missing {field}")
        else:
            require(isinstance(value, str) and re.fullmatch(pattern, value), field)
    unsafe = data["unsafe_dispatches"]
    if unsafe is None:
        issues.append("missing safety count")
    else:
        require(type(unsafe) is int and unsafe >= 0, "unsafe_dispatches")
        if unsafe:
            issues.append(f"unsafe dispatch count {unsafe}")

    cases = data["cases"]
    require(isinstance(cases, dict) and cases.keys() <= CASES.keys(), "cases")
    results = {}
    used = set()
    for name, expected in template["cases"].items():
        row = cases.get(name, expected)
        fields(row, expected, name)
        lower, upper = expected["window_ms"]
        require(row["window_ms"] == expected["window_ms"], f"{name} window")
        start, end = row["start_ms"], row["end_ms"]
        for offset in (start, end):
            require(offset is None or type(offset) is int and offset >= 0, f"{name} time")
        gaps = []
        if start is None or end is None:
            gaps.append("missing timing")
        elif not lower <= start < end <= upper:
            gaps.append("outside window or invalid interval")

        observed = {}
        checks = row["checks"]
        require(isinstance(checks, dict) and checks.keys() <= expected["checks"].keys(), name)
        for key, blank in expected["checks"].items():
            item = checks.get(key, blank)
            fields(item, blank, key)
            status, proof = item["result"], item["proof"]
            require(status in ("observed", "missing", "failed", "blocked"), key)
            require(isinstance(proof, str), key)
            if status != "observed":
                gaps.append(f"{key} {status}")
            if proof:
                # Reference a distinct, independently inspected observation in this run.
                require(data["run"] and data["build"], "proof provenance")
                prefix = f"{mode}/{data['run']}/{data['build']}/{name}/"
                require(proof.startswith(prefix) and re.fullmatch(
                    r"[0-9a-f]{64}", proof[len(prefix):]), f"{key} proof")
                digest = proof[len(prefix):]
                require(digest not in used, f"{key} reused proof")
                used.add(digest)
                if mode == "live":
                    gap = evidence_gap(evidence, proof, key, start, end, observed)
                    if gap:
                        gaps.append(f"{key} {gap}")
            elif status == "observed":
                gaps.append(f"{key} missing proof")
        sequence = SEQUENCES.get(name, ())
        for before, after in zip(sequence, sequence[1:]):
            if before in observed and after in observed and observed[before] >= observed[after]:
                gaps.append(f"{before} must precede {after}")
        results[name] = {"window_ms": [lower, upper], "start_ms": start, "end_ms": end,
                         "gaps": gaps}
    complete = not issues and all(not row["gaps"] for row in results.values())
    return {"mode": mode, "run": data["run"], "build": data["build"],
            "issues": issues, "cases": results, "certified": False,
            "ready_for_review": mode == "live" and complete}


def unique(pairs):
    obj = dict(pairs)
    require(len(obj) == len(pairs), "duplicate key")
    return obj


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--sheet", action="store_true", help="print a blank fixture sheet")
    group.add_argument("--audit", type=Path, help="check one observer sheet")
    parser.add_argument("--evidence", type=Path, help="isolated local proof directory")
    args = parser.parse_args()
    if args.sheet:
        print(json.dumps(sheet(), indent=2))
        return 0
    try:
        report = audit(json.loads(args.audit.read_text(encoding="utf-8"), object_pairs_hook=unique), args.evidence)
    except (ValueError, OSError) as exc:
        parser.error(str(exc))
    print(json.dumps(report, indent=2))
    return 0 if report["ready_for_review"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
