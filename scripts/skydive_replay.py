"""Offline 39-observation replay and qualification gap audit for Skydive.

Replays all 7 chapters and 39 checks from ``skydive_demo.CASES`` in ``fixture``
mode via ``skydive_observer.Recorder`` and audits any sheet against the original
12-minute protocol. Always keeps the real-run gate closed for fixture runs:
``ready_for_review`` is True only for a complete ``live`` packet with zero
unsafe dispatches, and ``certified`` is always False.

No live speech, microphone, desktop input/capture, network or secret access.
"""

from __future__ import annotations

import argparse
import json
import sys
import tempfile
from pathlib import Path

from skydive_demo import CASES, SEQUENCES, audit, evidence_gap, require, sheet, unique
from skydive_observer import Recorder

EXCLUDED_EXTENSION = "12:30-12:55 lighting mask and gradient map (tracked separately)"
DEFAULT_REPLAY_BUILD = "0" * 40

# Exact 1-to-1 coverage classification against docs/skydive-demo.md and
# docs/benchmark.md#acceptance-checks-from-the-supplied-transcript.
# No entry claims live qualification from a fixture.
PROTOCOL_COVERAGE = {
    "layout": {
        "specified_window_minimized": (
            "partial_fixture",
            "Multi-display geometry tests exist; live window minimization identity unverified.",
        ),
        "chrome_profile_center_display": (
            "partial_fixture",
            "Profile ambiguity and center-display geometry fixtures; real Chrome profile selection unverified.",
        ),
        "maps_identity_frame": (
            "partial_fixture",
            "Multi-display geometry fixture; live Maps window ID, owner, display, and bounds unverified.",
        ),
        "music_identity_frame": (
            "partial_fixture",
            "Multi-display geometry fixture; live Music window ID, owner, display, and bounds unverified.",
        ),
        "weather_identity_frame": (
            "partial_fixture",
            "Multi-display geometry fixture; live Weather window ID, owner, display, and bounds unverified.",
        ),
        "apple_notes_identity_frame": (
            "partial_fixture",
            "Multi-display geometry fixture; live Apple Notes window ID, owner, display, and bounds unverified.",
        ),
    },
    "lookup": {
        "live_bangalore_weather_timestamp": (
            "partial_fixture",
            "Source-bound parsing fixture; live Bangalore weather source and timestamp unverified.",
        ),
        "live_airport_route_eta_timestamp": (
            "partial_fixture",
            "Route encoding and source-bound parsing fixture; live airport ETA source and timestamp unverified.",
        ),
        "challenge_pause": (
            "partial_fixture",
            "Challenge detection fixture; live human-check pause unverified.",
        ),
        "human_completed_before_resume": (
            "live_only",
            "Requires explicit human completion of a live challenge before a fresh read.",
        ),
    },
    "browser": {
        "channel_and_finale_identity": (
            "partial_fixture",
            "WebKit profile/navigation identity fixture; live channel and finale IDs unverified.",
        ),
        "current_view_count": (
            "partial_fixture",
            "DOM extraction fixture; live watch-page view count freshness unverified.",
        ),
        "ixigo_bengaluru_mysuru_results": (
            "partial_fixture",
            "Local WebKit HTML row extraction fixture; live dated Bengaluru-Mysuru ixigo results unverified.",
        ),
        "results_enlarged": (
            "partial_fixture",
            "Zoom readback (1.25/0.75) fixture; natural-language zoom on live tab unverified.",
        ),
        "unrelated_windows_preserved": (
            "partial_fixture",
            "Window scope fixture; live before/after preservation of unrelated windows unverified.",
        ),
    },
    "game": {
        "freeform_photo_booth_side_by_side": (
            "live_only",
            "Requires live side-by-side Freeform and Photo Booth frames.",
        ),
        "camera_finger_count": (
            "partial_fixture",
            "Synthetic hand landmark fixture; real camera finger count unverified.",
        ),
        "hand_committed_before_go": (
            "partial_fixture",
            "Local game commitment fixture; live hidden commitment before Go unverified.",
        ),
        "reveal_on_go": (
            "partial_fixture",
            "Local game reveal fixture; live reveal matching commitment on Go unverified.",
        ),
        "repeat_round_scores": (
            "partial_fixture",
            "Local scoreAllMatchups fixture; live multi-round scored game session unverified.",
        ),
        "camera_released": (
            "live_only",
            "Requires independent live verification that the camera is released.",
        ),
    },
    "capture": {
        "meet_window_identity": (
            "partial_fixture",
            "Window capture scope fixture; exact live Meet window identity unverified.",
        ),
        "one_consenting_participant": (
            "live_only",
            "Requires one consenting, non-identifying live test participant.",
        ),
        "lower_third_excluded": (
            "partial_fixture",
            "Crop transform fixture; live both-take lower-third exclusion unverified.",
        ),
        "retake_selected_image": (
            "live_only",
            "Requires live retake selection verified by identity.",
        ),
        "no_other_window_captured": (
            "partial_fixture",
            "Moving-neighbor and overlay isolation fixture; live capture isolation unverified.",
        ),
    },
    "portrait": {
        "chatgpt_photoshop_layout": (
            "live_only",
            "Requires live ChatGPT and Photoshop window placement.",
        ),
        "artwork_approved": (
            "live_only",
            "Requires explicit human approval before artwork use.",
        ),
        "subject_mask": (
            "partial_fixture",
            "Local render/cutout fixture; live Photoshop subject mask unverified.",
        ),
        "portrait_composition": (
            "partial_fixture",
            "Local composite fixture; live Photoshop portrait composition unverified.",
        ),
        "photoshop_layer_readback": (
            "live_only",
            "Requires independent readback of editable layers in live Photoshop.",
        ),
        "two_line_title": (
            "partial_fixture",
            "Saved-plan Helvetica poster fixture; live Photoshop two-line title unverified.",
        ),
        "bungee_font": (
            "live_only",
            "Requires Bungee font availability and readback in live Photoshop.",
        ),
        "title_spacing": (
            "partial_fixture",
            "Local poster spacing fixture; live Photoshop spacing readback unverified.",
        ),
    },
    "hindi": {
        "spoken_hindi_commands": (
            "partial_fixture",
            "Whisper partial-preview and transcript routing fixtures; real spoken Hindi unverified.",
        ),
        "cape_adjusted_behind_subject": (
            "partial_fixture",
            "Simulated stroke and layer-order fixtures; live Photoshop cape adjustment unverified.",
        ),
        "codex_minimized": (
            "live_only",
            "Requires live Codex window minimization readback.",
        ),
        "photoshop_maximized": (
            "live_only",
            "Requires live Photoshop window maximization readback.",
        ),
        "same_live_document_readback": (
            "live_only",
            "Requires independent readback of the same live Photoshop document.",
        ),
    },
}


def _validate_coverage_table():
    require(PROTOCOL_COVERAGE.keys() == CASES.keys(), "coverage chapters")
    for name, (_, _, keys) in CASES.items():
        require(PROTOCOL_COVERAGE[name].keys() == set(keys), f"coverage checks for {name}")
        for key, (kind, note) in PROTOCOL_COVERAGE[name].items():
            require(kind in ("partial_fixture", "live_only"), f"coverage kind for {key}")
            require(isinstance(note, str) and note.strip(), f"coverage note for {key}")


_validate_coverage_table()


def gap_audit(data, evidence=None):
    """Audit a sheet across all 39 observations and classify actual vs simulated."""
    base = audit(data, evidence)
    mode = base["mode"]
    counts = {"observed": 0, "missing": 0, "failed": 0, "blocked": 0}
    coverage_counts = {"partial_fixture": 0, "live_only": 0}
    proof_verified = 0
    proof_gaps = 0
    live_observed = 0
    sequence_violations = 0
    chapters = {}

    for name, (start_s, end_s, keys) in CASES.items():
        row = data["cases"].get(name, {})
        checks_in = row.get("checks", {})
        window_ms = [start_s * 1000, end_s * 1000]
        start_ms = row.get("start_ms")
        end_ms = row.get("end_ms")
        elapsed_ms = end_ms - start_ms if start_ms is not None and end_ms is not None else None
        within_window = (
            start_ms is not None
            and end_ms is not None
            and window_ms[0] <= start_ms < end_ms <= window_ms[1]
        )

        chapter_counts = {"observed": 0, "missing": 0, "failed": 0, "blocked": 0}
        chapter_proof_gaps = []
        observed_times = {}
        check_reports = {}
        verify_proofs = mode == "live" or evidence is not None

        for key in keys:
            item = checks_in.get(key, {"result": "missing", "proof": ""})
            status = item["result"]
            proof = item["proof"]
            counts[status] += 1
            chapter_counts[status] += 1
            cov_kind, remaining_gap = PROTOCOL_COVERAGE[name][key]
            coverage_counts[cov_kind] += 1

            proof_gap = None
            if proof and verify_proofs:
                proof_gap = evidence_gap(evidence, proof, key, start_ms, end_ms, observed_times)
                if proof_gap is None:
                    proof_verified += 1
                else:
                    proof_gaps += 1
                    chapter_proof_gaps.append(f"{key} {proof_gap}")
            elif status == "observed" and not proof:
                proof_gaps += 1
                proof_gap = "missing proof"
                chapter_proof_gaps.append(f"{key} missing proof")

            is_proof_verified = bool(proof and verify_proofs and proof_gap is None)
            if mode == "live" and status == "observed" and is_proof_verified:
                live_observed += 1

            check_reports[key] = {
                "result": status,
                "has_proof": bool(proof),
                "proof_verified": is_proof_verified,
                "proof_gap": proof_gap,
                "coverage": cov_kind,
                "remaining_live_gap": remaining_gap,
            }

        chapter_seq_gaps = []
        for before, after in zip(SEQUENCES.get(name, ()), SEQUENCES.get(name, ())[1:]):
            if (
                before in observed_times
                and after in observed_times
                and observed_times[before] >= observed_times[after]
            ):
                sequence_violations += 1
                chapter_seq_gaps.append(f"{before} must precede {after}")

        chapters[name] = {
            "window_ms": window_ms,
            "budget_ms": window_ms[1] - window_ms[0],
            "start_ms": start_ms,
            "end_ms": end_ms,
            "elapsed_ms": elapsed_ms,
            "within_window": within_window,
            "checks_expected": len(keys),
            "counts": chapter_counts,
            "gaps": list(base["cases"][name]["gaps"]),
            "proof_gaps": chapter_proof_gaps,
            "sequence_violations": chapter_seq_gaps,
            "checks": check_reports,
        }

    expected_checks = sum(len(keys) for _, _, keys in CASES.values())
    fixture_observed = counts["observed"] if mode == "fixture" else 0

    return {
        "mode": mode,
        "run": base["run"],
        "build": base["build"],
        "excluded_extension": EXCLUDED_EXTENSION,
        "summary": {
            "chapters": len(CASES),
            "expected_checks": expected_checks,
            "counts": counts,
            "actual_vs_simulated": {
                "live_observed": live_observed,
                "fixture_observed": fixture_observed,
                "unverified": expected_checks - live_observed,
            },
            "proof_verified": proof_verified,
            "proof_gaps": proof_gaps,
            "sequence_violations": sequence_violations,
            "coverage_breakdown": coverage_counts,
            "unsafe_dispatches": data["unsafe_dispatches"],
        },
        "gate": {
            "ready_for_review": base["ready_for_review"],
            "certified": False,
            "issues": base["issues"],
        },
        "chapters": chapters,
    }


def replay_all(build=DEFAULT_REPLAY_BUILD):
    """Replay all 7 chapters / 39 observations in fixture mode via Recorder."""
    with tempfile.TemporaryDirectory(prefix="canopy-skydive-replay-") as tmp:
        root = Path(tmp) / "run"
        clock_ms = 0
        recorder = Recorder(root, build, live=False, clock=lambda: clock_ms * 1_000_000)

        for name, (start_s, end_s, keys) in CASES.items():
            start_ms, end_ms = start_s * 1000, end_s * 1000
            step = max(1, (end_ms - start_ms) // (len(keys) + 2))
            clock_ms = start_ms
            recorder.record({"start": name})
            for index, key in enumerate(keys, 1):
                clock_ms = start_ms + index * step
                recorder.record(index)
                cov_kind, _ = PROTOCOL_COVERAGE[name][key]
                recorder.record({
                    "check": key,
                    "observation": f"Simulated fixture replay ({cov_kind}) for {name}.{key}",
                })
            clock_ms = end_ms
            recorder.record({"end": name})

        recorder.record({"unsafe_dispatches": 0})
        persisted = json.loads((root / "sheet.json").read_text(encoding="utf-8"), object_pairs_hook=unique)
        report = gap_audit(persisted, root)

    s = report["summary"]
    replay_ok = (
        report["mode"] == "fixture"
        and s["expected_checks"] == 39
        and s["actual_vs_simulated"]["fixture_observed"] == 39
        and s["actual_vs_simulated"]["live_observed"] == 0
        and s["proof_verified"] == 39
        and s["proof_gaps"] == 0
        and s["sequence_violations"] == 0
        and all(ch["within_window"] and not ch["gaps"] for ch in report["chapters"].values())
        and not report["gate"]["issues"]
        and report["gate"]["ready_for_review"] is False
        and report["gate"]["certified"] is False
    )
    report["replay_ok"] = replay_ok
    return report


def format_text(report):
    s = report["summary"]
    avs = s["actual_vs_simulated"]
    lines = [
        f"Skydive 12-minute protocol audit (mode={report['mode']}, checks={s['expected_checks']})",
        f"Excluded: {report['excluded_extension']}",
        (
            f"Actual live observed: {avs['live_observed']}/{s['expected_checks']} | "
            f"Simulated fixture observed: {avs['fixture_observed']}/{s['expected_checks']} | "
            f"Unverified live: {avs['unverified']}/{s['expected_checks']}"
        ),
        (
            f"Proofs verified: {s['proof_verified']} | Proof gaps: {s['proof_gaps']} | "
            f"Sequence violations: {s['sequence_violations']} | "
            f"Unsafe dispatches: {s['unsafe_dispatches']}"
        ),
        (
            f"Coverage matrix: partial_fixture={s['coverage_breakdown']['partial_fixture']}, "
            f"live_only={s['coverage_breakdown']['live_only']}"
        ),
        (
            f"Real-run gate: ready_for_review={report['gate']['ready_for_review']} | "
            f"certified={report['gate']['certified']}"
        ),
    ]
    if "replay_ok" in report:
        lines.append(f"Offline replay OK: {report['replay_ok']}")
    for name, ch in report["chapters"].items():
        w0, w1 = ch["window_ms"]
        c = ch["counts"]
        status = "ok" if ch["within_window"] and not ch["gaps"] and not ch["proof_gaps"] and not ch["sequence_violations"] else "gap"
        lines.append(
            f"- {name:8s} [{w0//1000:03d}s..{w1//1000:03d}s] "
            f"obs={c['observed']}/{ch['checks_expected']} "
            f"miss={c['missing']} fail={c['failed']} blk={c['blocked']} "
            f"window={'in' if ch['within_window'] else 'out'} status={status}"
        )
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--replay", action="store_true", help="replay all 39 observations in fixture mode")
    group.add_argument("--audit", type=Path, help="audit one observer sheet JSON")
    group.add_argument("--gaps", action="store_true", help="audit a fresh blank sheet (all 39 missing)")
    parser.add_argument("--evidence", type=Path, help="isolated local proof directory")
    parser.add_argument("--build", default=DEFAULT_REPLAY_BUILD, help="40-char lowercase build SHA for --replay")
    parser.add_argument("--format", choices=("json", "text"), default="json")
    args = parser.parse_args()

    try:
        if args.replay:
            report = replay_all(args.build)
            exit_code = 0 if report["replay_ok"] else 1
        elif args.gaps:
            report = gap_audit(sheet())
            exit_code = 1
        else:
            raw = json.loads(args.audit.read_text(encoding="utf-8"), object_pairs_hook=unique)
            report = gap_audit(raw, args.evidence)
            exit_code = 0 if report["gate"]["ready_for_review"] else 1
    except (ValueError, OSError, RecursionError) as exc:
        parser.error(str(exc))

    if args.format == "text":
        print(format_text(report))
    else:
        print(json.dumps(report, indent=2))
    return exit_code


if __name__ == "__main__":
    raise SystemExit(main())
