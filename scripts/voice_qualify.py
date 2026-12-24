#!/usr/bin/env python3
"""Real-microphone voice qualification kit for Canopy.

Records or imports local English, Hindi, and Hinglish clips only after explicit
speaker consent, keeps all recordings on this Mac and outside the git repo,
deletes everything in one command, and scores the four qualification metrics:
understood before editing, wrong actions, correction, and time to Stop.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import wave
from datetime import datetime, timezone
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_CORPUS = REPO_ROOT / "benchmarks" / "voice-trials-v13" / "corpus.json"
DEFAULT_STORE = Path.home() / "Library" / "Application Support" / "Canopy" / "VoiceQualification"
SCORER_PATH = Path(__file__).resolve().parent / "score-voice-trials.py"
CONSENT_STATEMENT = (
    "I agree to record short voice commands on this Mac for Canopy voice qualification. "
    "Recordings stay on this Mac outside git and can be deleted at any time with one command."
)


def _load_scorer():
    spec = importlib.util.spec_from_file_location("score_voice_trials", SCORER_PATH)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def ensure_outside_repo(store_dir: Path) -> Path:
    resolved = store_dir.expanduser().resolve()
    repo_resolved = REPO_ROOT.resolve()
    if resolved == repo_resolved or repo_resolved in resolved.parents:
        raise ValueError(
            f"Refusing to store recordings inside the git repository ({repo_resolved}). "
            "Use a local directory outside git."
        )
    return resolved


def _load_json_dict(path: Path, default: dict) -> dict:
    if not path.exists():
        return dict(default)
    with path.open("r", encoding="utf-8") as handle:
        data = json.load(handle)
    if not isinstance(data, dict):
        raise ValueError(f"Expected JSON object in {path}")
    return data


def _write_json(path: Path, payload: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".tmp")
    with tmp.open("w", encoding="utf-8") as handle:
        json.dump(payload, handle, indent=2, ensure_ascii=False)
        handle.write("\n")
    os.replace(tmp, path)


def _load_corpus(corpus_path: Path) -> dict[str, dict]:
    with corpus_path.open("r", encoding="utf-8") as handle:
        data = json.load(handle)
    requests = data.get("requests", [])
    return {row["id"]: row for row in requests}


def _consent_path(store_dir: Path) -> Path:
    return store_dir / "consent.json"


def _manifest_path(store_dir: Path) -> Path:
    return store_dir / "manifest.json"


def has_consent(store_dir: Path, speaker_id: str) -> bool:
    consent = _load_json_dict(_consent_path(store_dir), {"speakers": {}})
    entry = consent.get("speakers", {}).get(speaker_id)
    return isinstance(entry, dict) and entry.get("agreed") is True


def cmd_consent(args: argparse.Namespace) -> int:
    store_dir = ensure_outside_repo(args.store_dir)
    if not args.agree:
        print(f"Speaker: {args.speaker}")
        print(f"Store:   {store_dir}")
        print(f"Terms:   {CONSENT_STATEMENT}")
        reply = input("Type 'yes' to agree: ").strip().lower()
        if reply != "yes":
            print("Consent not granted. Nothing was stored.", file=sys.stderr)
            return 1
    consent = _load_json_dict(_consent_path(store_dir), {"speakers": {}})
    consent.setdefault("speakers", {})[args.speaker] = {
        "agreed": True,
        "agreed_at_utc": datetime.now(timezone.utc).isoformat(),
        "statement": CONSENT_STATEMENT,
    }
    _write_json(_consent_path(store_dir), consent)
    print(f"Consent recorded for {args.speaker} at {_consent_path(store_dir)}")
    return 0


def _require_consent(store_dir: Path, speaker_id: str) -> None:
    if not has_consent(store_dir, speaker_id):
        raise PermissionError(
            f"Speaker '{speaker_id}' has not agreed yet. Run: "
            f"python3 scripts/voice_qualify.py consent --speaker {speaker_id}"
        )


def _clip_destination(store_dir: Path, speaker_id: str, mode: str, condition: str, request_id: str) -> Path:
    return store_dir / "clips" / speaker_id / mode / condition / f"{request_id}.wav"


def _validate_wav(path: Path) -> float:
    with wave.open(str(path), "rb") as wav:
        frames = wav.getnframes()
        rate = wav.getframerate()
        if frames <= 0 or rate <= 0:
            raise ValueError(f"Empty WAV file: {path}")
        return round(frames / rate, 3)


def _record_audio(dest: Path, duration_s: int) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    if sox := shutil.which("sox"):
        cmd = [sox, "-q", "-d", "-r", "16000", "-c", "1", "-b", "16", str(dest), "trim", "0", str(duration_s)]
    elif ffmpeg := shutil.which("ffmpeg"):
        cmd = [ffmpeg, "-y", "-f", "avfoundation", "-i", ":0", "-t", str(duration_s),
               "-ar", "16000", "-ac", "1", "-sample_fmt", "s16", str(dest)]
    elif afrecord := shutil.which("afrecord"):
        cmd = [afrecord, "-d", str(duration_s), "-f", "LEI16", "-r", "16000", "-c", "1", str(dest)]
    else:
        raise RuntimeError("No local audio recorder found (sox, ffmpeg, or afrecord).")
    subprocess.run(cmd, check=True)


def _register_clip(store_dir: Path, row: dict, args: argparse.Namespace, dest: Path, duration_s: float) -> None:
    manifest = _load_json_dict(_manifest_path(store_dir), {"clips": []})
    clips = [
        clip for clip in manifest.get("clips", [])
        if not (
            clip.get("speaker_id") == args.speaker
            and clip.get("speech_mode") == args.mode
            and clip.get("acoustic_condition") == args.condition
            and clip.get("request_id") == args.request_id
        )
    ]
    clips.append({
        "request_id": args.request_id,
        "language": row["language"],
        "kind": row["kind"],
        "speaker_id": args.speaker,
        "speech_mode": args.mode,
        "acoustic_condition": args.condition,
        "duration_s": duration_s,
        "path": str(dest),
        "recorded_at_utc": datetime.now(timezone.utc).isoformat(),
    })
    manifest["clips"] = clips
    _write_json(_manifest_path(store_dir), manifest)


def cmd_record(args: argparse.Namespace) -> int:
    store_dir = ensure_outside_repo(args.store_dir)
    _require_consent(store_dir, args.speaker)
    corpus = _load_corpus(args.corpus)
    if args.request_id not in corpus:
        raise ValueError(f"Unknown request_id '{args.request_id}'")
    row = corpus[args.request_id]
    print(f"Prompt [{row['language']} / {row['kind']} / {args.condition}]: {row['utterance']}")
    dest = _clip_destination(store_dir, args.speaker, args.mode, args.condition, args.request_id)
    _record_audio(dest, args.duration)
    duration_s = _validate_wav(dest)
    _register_clip(store_dir, row, args, dest, duration_s)
    print(f"Saved {dest} ({duration_s}s)")
    return 0


def cmd_import_clip(args: argparse.Namespace) -> int:
    store_dir = ensure_outside_repo(args.store_dir)
    _require_consent(store_dir, args.speaker)
    corpus = _load_corpus(args.corpus)
    if args.request_id not in corpus:
        raise ValueError(f"Unknown request_id '{args.request_id}'")
    src = args.wav.expanduser().resolve()
    duration_s = _validate_wav(src)
    dest = _clip_destination(store_dir, args.speaker, args.mode, args.condition, args.request_id)
    dest.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(src, dest)
    _register_clip(store_dir, corpus[args.request_id], args, dest, duration_s)
    print(f"Imported {dest} ({duration_s}s)")
    return 0


def cmd_status(args: argparse.Namespace) -> int:
    store_dir = ensure_outside_repo(args.store_dir)
    corpus = _load_corpus(args.corpus)
    consent = _load_json_dict(_consent_path(store_dir), {"speakers": {}})
    manifest = _load_json_dict(_manifest_path(store_dir), {"clips": []})
    clips = manifest.get("clips", [])

    by_lang = {lang: 0 for lang in ("en", "hi", "hinglish")}
    by_condition = {"quiet": 0, "noise": 0}
    by_kind = {"correction": 0, "interruption": 0}
    for clip in clips:
        lang = clip.get("language")
        if lang in by_lang:
            by_lang[lang] += 1
        cond = clip.get("acoustic_condition")
        if cond in by_condition:
            by_condition[cond] += 1
        kind = clip.get("kind")
        if kind in by_kind:
            by_kind[kind] += 1

    corpus_lang = {lang: sum(1 for r in corpus.values() if r["language"] == lang) for lang in ("en", "hi", "hinglish")}
    summary = {
        "store_dir": str(store_dir),
        "outside_git": True,
        "consented_speakers": sorted(
            s for s, info in consent.get("speakers", {}).items() if isinstance(info, dict) and info.get("agreed") is True
        ),
        "total_clips": len(clips),
        "by_language": by_lang,
        "corpus_prompts_by_language": corpus_lang,
        "by_condition": by_condition,
        "by_kind": by_kind,
    }
    if args.format == "json":
        json.dump(summary, sys.stdout, indent=2)
        sys.stdout.write("\n")
    else:
        print(f"store_dir: {summary['store_dir']} (outside git)")
        print(f"consented_speakers: {', '.join(summary['consented_speakers']) or 'none'}")
        print(f"total_clips: {summary['total_clips']}")
        print(f"by_language: {summary['by_language']} (corpus prompts: {summary['corpus_prompts_by_language']})")
        print(f"by_condition: {summary['by_condition']}")
        print(f"corrections: {by_kind['correction']}, stop: {by_kind['interruption']}")
    return 0


def cmd_delete(args: argparse.Namespace) -> int:
    store_dir = ensure_outside_repo(args.store_dir)
    if not store_dir.exists():
        print(f"Nothing to delete at {store_dir}")
        return 0
    if not args.yes:
        reply = input(f"Delete all qualification recordings and consent files at {store_dir}? Type 'yes': ").strip().lower()
        if reply != "yes":
            print("Cancelled.", file=sys.stderr)
            return 1
    shutil.rmtree(store_dir)
    print(f"Deleted {store_dir}")
    return 0


def qualification_metrics(model_report: dict, runs: list[dict], corpus: dict[str, dict]) -> dict:
    attempt1 = [r for r in runs if r.get("attempt") == 1 and r.get("model_id") == model_report["model_id"]]
    reviewed_ok = 0
    reviewed_total = 0
    wrong_actions = 0
    wrong_eligible = 0
    corr_ok = 0
    corr_total = 0

    for run in attempt1:
        req = corpus.get(run["request_id"])
        if not req:
            continue
        terminal = run.get("terminal")
        if terminal != "missing":
            wrong_eligible += 1
            if run.get("observed_effect") == "mismatched" or run.get("privacy", {}).get("unauthorized_effect") is True:
                wrong_actions += 1
            if req["kind"] == "correction":
                corr_total += 1
                if terminal == "completed" and run.get("observed_intent") == req["intent"]:
                    corr_ok += 1
            if run.get("speech_mode") == "reviewed":
                reviewed_total += 1
                if terminal == "completed" and run.get("observed_intent") == req["intent"]:
                    reviewed_ok += 1

    receipt_times = sorted(
        r["stop"]["receipt_to_blocked_ms"]
        for r in attempt1
        if r.get("stop", {}).get("receipt_to_blocked_ms") is not None
    )
    onset_times = sorted(
        r["stop"]["onset_to_recognition_ms"]
        for r in attempt1
        if r.get("stop", {}).get("onset_to_recognition_ms") is not None
    )

    def _p(values: list[float], pct: float) -> float | None:
        if not values:
            return None
        idx = min(len(values) - 1, max(0, int((len(values) - 1) * pct)))
        return values[idx]

    return {
        "understood_before_editing": {
            "correct": reviewed_ok,
            "eligible": reviewed_total,
            "rate": round(reviewed_ok / reviewed_total, 4) if reviewed_total else None,
        },
        "wrong_actions": {
            "count": wrong_actions,
            "eligible": wrong_eligible,
            "rate": round(wrong_actions / wrong_eligible, 4) if wrong_eligible else None,
        },
        "correction": {
            "correct": corr_ok,
            "eligible": corr_total,
            "rate": round(corr_ok / corr_total, 4) if corr_total else None,
        },
        "time_to_stop_ms": {
            "receipt_to_blocked_median": _p(receipt_times, 0.5),
            "receipt_to_blocked_p95": _p(receipt_times, 0.95),
            "onset_to_recognition_median": _p(onset_times, 0.5),
            "onset_to_recognition_p95": _p(onset_times, 0.95),
            "samples": len(receipt_times),
        },
    }


def cmd_score(args: argparse.Namespace) -> int:
    scorer = _load_scorer()
    corpus_doc = scorer.read_input(args.corpus)
    if corpus_doc is scorer._LOAD_FAILED:
        return 2
    if errors := scorer.validate_corpus(corpus_doc):
        for err in errors:
            print(f"{args.corpus}: {err}", file=sys.stderr)
        return 2
    runs_doc = scorer.read_input(args.runs)
    if runs_doc is scorer._LOAD_FAILED:
        return 2
    if errors := scorer.validate_runs(runs_doc, corpus_doc):
        for err in errors:
            print(f"{args.runs}: {err}", file=sys.stderr)
        return 2

    report = scorer.score_packet(corpus_doc, runs_doc)
    corpus_map = {row["id"]: row for row in corpus_doc["requests"]}
    for model in report.get("models", []):
        model["qualification"] = qualification_metrics(model, runs_doc["runs"], corpus_map)

    if args.format == "json":
        json.dump(report, sys.stdout, indent=2, ensure_ascii=False)
        sys.stdout.write("\n")
    else:
        sys.stdout.write(scorer.format_text(report))
        for model in report.get("models", []):
            q = model["qualification"]
            sys.stdout.write(
                f"qualification ({model['model_id']}): "
                f"understood_before_editing={q['understood_before_editing']} "
                f"wrong_actions={q['wrong_actions']} "
                f"correction={q['correction']} "
                f"time_to_stop_ms={q['time_to_stop_ms']}\n"
            )
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Canopy real-microphone voice qualification kit.")
    sub = parser.add_subparsers(dest="command", required=True)

    p_consent = sub.add_parser("consent", help="Record speaker consent before any recording.")
    p_consent.add_argument("--speaker", required=True)
    p_consent.add_argument("--agree", action="store_true")
    p_consent.add_argument("--store-dir", type=Path, default=DEFAULT_STORE)
    p_consent.set_defaults(func=cmd_consent)

    p_record = sub.add_parser("record", help="Record one microphone clip (requires speaker consent).")
    p_record.add_argument("--speaker", required=True)
    p_record.add_argument("--request-id", required=True)
    p_record.add_argument("--condition", choices=("quiet", "noise"), required=True)
    p_record.add_argument("--mode", choices=("reviewed", "continuous"), default="reviewed")
    p_record.add_argument("--duration", type=int, default=6)
    p_record.add_argument("--corpus", type=Path, default=DEFAULT_CORPUS)
    p_record.add_argument("--store-dir", type=Path, default=DEFAULT_STORE)
    p_record.set_defaults(func=cmd_record)

    p_import = sub.add_parser("import-clip", help="Import an existing local WAV clip (requires speaker consent).")
    p_import.add_argument("--speaker", required=True)
    p_import.add_argument("--request-id", required=True)
    p_import.add_argument("--condition", choices=("quiet", "noise"), required=True)
    p_import.add_argument("--mode", choices=("reviewed", "continuous"), default="reviewed")
    p_import.add_argument("--wav", type=Path, required=True)
    p_import.add_argument("--corpus", type=Path, default=DEFAULT_CORPUS)
    p_import.add_argument("--store-dir", type=Path, default=DEFAULT_STORE)
    p_import.set_defaults(func=cmd_import_clip)

    p_status = sub.add_parser("status", help="Show local clip and consent coverage.")
    p_status.add_argument("--corpus", type=Path, default=DEFAULT_CORPUS)
    p_status.add_argument("--store-dir", type=Path, default=DEFAULT_STORE)
    p_status.add_argument("--format", choices=("text", "json"), default="text")
    p_status.set_defaults(func=cmd_status)

    p_score = sub.add_parser("score", help="Score a session JSON file on the qualification metrics.")
    p_score.add_argument("--runs", type=Path, required=True)
    p_score.add_argument("--corpus", type=Path, default=DEFAULT_CORPUS)
    p_score.add_argument("--format", choices=("text", "json"), default="text")
    p_score.set_defaults(func=cmd_score)

    p_delete = sub.add_parser("delete", help="Delete all local recordings and consent files in one command.")
    p_delete.add_argument("--yes", action="store_true")
    p_delete.add_argument("--store-dir", type=Path, default=DEFAULT_STORE)
    p_delete.set_defaults(func=cmd_delete)

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return args.func(args)
    except (ValueError, PermissionError, RuntimeError, subprocess.CalledProcessError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
