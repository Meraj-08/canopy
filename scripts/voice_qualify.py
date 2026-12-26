#!/usr/bin/env python3
"""Real-microphone voice qualification kit for Canopy.

Records or imports local English, Hindi, and Hinglish clips only after explicit
speaker consent, keeps all recordings on this Mac outside any git repository,
deletes only the kit's own files in one command, and scores the four
qualification metrics: understood before editing, wrong actions, correction,
and time to Stop.
"""

from __future__ import annotations

import argparse
import contextlib
import fcntl
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import threading
import uuid
import wave
from datetime import datetime, timezone
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_CORPUS = REPO_ROOT / "benchmarks" / "voice-trials-v13" / "corpus.json"
DEFAULT_STORE = Path.home() / "Library" / "Application Support" / "Canopy" / "VoiceQualification"
SCORER_PATH = Path(__file__).resolve().parent / "score-voice-trials.py"
MARKER_NAME = ".canopy-voice-qualify.json"
MARKER_ID = "canopy.voice-qualify.v1"
SAFE_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,40}$")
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


def _check_no_symlinks_on_path(path: Path) -> None:
    expanded = path.expanduser()
    if expanded.is_symlink():
        raise ValueError(f"Refusing symlink in store path: {expanded}")
    cur = Path("/") if expanded.is_absolute() else Path.cwd()
    for part in expanded.parts:
        if part in ("/", ""):
            continue
        cur = cur / part
        if cur.is_symlink() and str(cur) not in ("/var", "/tmp", "/etc"):
            raise ValueError(f"Refusing symlink in store path: {cur}")


def _check_no_symlinks_inside(root: Path) -> None:
    if not root.exists():
        return
    if root.is_symlink():
        raise ValueError(f"Refusing symlink store directory: {root}")
    for current, dirs, files in os.walk(root, followlinks=False):
        cur_path = Path(current)
        for name in list(dirs) + list(files):
            candidate = cur_path / name
            if candidate.is_symlink():
                raise ValueError(f"Refusing symlink inside store: {candidate}")


def validate_identifier(value: str, label: str) -> str:
    if not SAFE_ID_RE.fullmatch(value):
        raise ValueError(
            f"Invalid {label} '{value}': must match [A-Za-z0-9_-]{{1,40}}."
        )
    return value


def ensure_safe_store(store_dir: Path, *, require_existing_marker: bool = False) -> Path:
    _check_no_symlinks_on_path(store_dir)
    resolved = store_dir.expanduser().resolve()
    home = Path.home().resolve()
    if resolved == home or resolved in home.parents:
        raise ValueError(f"Refusing home directory or its parent as store: {resolved}")
    for candidate in (resolved, *resolved.parents):
        if (candidate / ".git").exists():
            raise ValueError(
                f"Refusing to store recordings inside a git repository ({candidate}). "
                "Use a local directory outside git."
            )
    if resolved.exists():
        _check_no_symlinks_inside(resolved)
        marker = resolved / MARKER_NAME
        if not marker.is_file() or marker.is_symlink():
            raise ValueError(
                f"Refusing directory without qualification kit marker ({MARKER_NAME}): {resolved}"
            )
        try:
            data = json.loads(marker.read_text(encoding="utf-8"))
        except Exception as exc:
            raise ValueError(f"Invalid qualification kit marker in {resolved}: {exc}") from exc
        if not isinstance(data, dict) or data.get("kit") != MARKER_ID:
            raise ValueError(f"Unrecognized qualification kit marker in {resolved}")
    elif require_existing_marker:
        return resolved
    return resolved


def _ensure_store_initialized(store_dir: Path) -> None:
    if not store_dir.exists():
        store_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        os.chmod(store_dir, 0o700)
    marker = store_dir / MARKER_NAME
    if not marker.exists():
        _write_json(marker, {"kit": MARKER_ID, "created_at_utc": datetime.now(timezone.utc).isoformat()})


def _load_json_dict(path: Path, default: dict) -> dict:
    if not path.exists():
        return dict(default)
    with path.open("r", encoding="utf-8") as handle:
        data = json.load(handle)
    if not isinstance(data, dict):
        raise ValueError(f"Expected JSON object in {path}")
    return data


def _write_json(path: Path, payload: dict) -> None:
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(path.parent, 0o700)
    tmp = path.with_name(f".{path.name}.{uuid.uuid4().hex}.tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        json.dump(payload, handle, indent=2, ensure_ascii=False)
        handle.write("\n")
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)


_PROCESS_LOCKS_GUARD = threading.Lock()
_PROCESS_LOCKS: dict[Path, threading.RLock] = {}
_THREAD_STATE = threading.local()


def _lock_path_for(store_dir: Path) -> Path:
    resolved = store_dir.expanduser().resolve()
    return resolved.parent / f".{resolved.name}.canopy-voice-qualify.lock"


@contextlib.contextmanager
def _store_lock(store_dir: Path):
    lock_path = _lock_path_for(store_dir)
    if lock_path.is_symlink():
        raise ValueError(f"Refusing symlink lock file: {lock_path}")
    with _PROCESS_LOCKS_GUARD:
        tlock = _PROCESS_LOCKS.setdefault(lock_path, threading.RLock())
    tlock.acquire()
    depths: dict[Path, int] = getattr(_THREAD_STATE, "depths", {})
    _THREAD_STATE.depths = depths
    depth = depths.get(lock_path, 0)
    fd = None
    try:
        if depth == 0:
            lock_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
            fcntl.flock(fd, fcntl.LOCK_EX)
        depths[lock_path] = depth + 1
        yield
    finally:
        depths[lock_path] = depth
        if fd is not None:
            try:
                fcntl.flock(fd, fcntl.LOCK_UN)
            finally:
                os.close(fd)
        tlock.release()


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
    speaker = validate_identifier(args.speaker, "speaker")
    store_dir = ensure_safe_store(args.store_dir)
    print(f"Speaker: {speaker}")
    print(f"Store:   {store_dir}")
    print(f"Terms:   {CONSENT_STATEMENT}")
    if not args.agree:
        reply = input("Type 'yes' to agree: ").strip().lower()
        if reply != "yes":
            print("Consent not granted. Nothing was stored.", file=sys.stderr)
            return 1
    with _store_lock(store_dir):
        _ensure_store_initialized(store_dir)
        consent = _load_json_dict(_consent_path(store_dir), {"speakers": {}})
        consent.setdefault("speakers", {})[speaker] = {
            "agreed": True,
            "agreed_at_utc": datetime.now(timezone.utc).isoformat(),
            "statement": CONSENT_STATEMENT,
        }
        _write_json(_consent_path(store_dir), consent)
    print(f"Consent recorded for {speaker} at {_consent_path(store_dir)}")
    return 0


def _require_consent(store_dir: Path, speaker_id: str) -> None:
    if not has_consent(store_dir, speaker_id):
        raise PermissionError(
            f"Speaker '{speaker_id}' has not agreed yet. Run: "
            f"python3 scripts/voice_qualify.py consent --speaker {speaker_id}"
        )


def _staging_destination(store_dir: Path, speaker_id: str, mode: str, condition: str, request_id: str) -> Path:
    speaker_id = validate_identifier(speaker_id, "speaker")
    request_id = validate_identifier(request_id, "request-id")
    staging_dir = (store_dir / "staging").resolve()
    store_resolved = store_dir.resolve()
    if store_resolved not in staging_dir.parents:
        raise ValueError(f"Staging directory escapes store directory: {staging_dir}")
    if staging_dir.is_symlink():
        raise ValueError(f"Refusing symlink staging directory: {staging_dir}")
    staging_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(staging_dir, 0o700)
    token = uuid.uuid4().hex
    staged = (staging_dir / f"{speaker_id}-{mode}-{condition}-{request_id}-{token}.wav").resolve()
    if staging_dir not in staged.parents:
        raise ValueError(f"Staging destination escapes staging directory: {staged}")
    fd = os.open(staged, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    os.close(fd)
    return staged


def _clip_destination(store_dir: Path, speaker_id: str, mode: str, condition: str, request_id: str) -> Path:
    speaker_id = validate_identifier(speaker_id, "speaker")
    request_id = validate_identifier(request_id, "request-id")
    dest = (store_dir / "clips" / speaker_id / mode / condition / f"{request_id}.wav").resolve()
    store_resolved = store_dir.resolve()
    if store_resolved not in dest.parents:
        raise ValueError(f"Clip destination escapes store directory: {dest}")
    return dest


def _validate_wav(path: Path) -> float:
    with wave.open(str(path), "rb") as wav:
        frames = wav.getnframes()
        rate = wav.getframerate()
        if frames <= 0 or rate <= 0:
            raise ValueError(f"Empty WAV file: {path}")
        return round(frames / rate, 3)


def _record_audio(dest: Path, duration_s: int) -> None:
    dest.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(dest.parent, 0o700)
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
    os.chmod(dest, 0o600)


def _register_staging(store_dir: Path, staged: Path) -> None:
    with _store_lock(store_dir):
        manifest = _load_json_dict(_manifest_path(store_dir), {"clips": [], "staging": [], "pending_clips": []})
        staging = [p for p in manifest.get("staging", []) if p != str(staged)]
        staging.append(str(staged))
        manifest["staging"] = staging
        _write_json(_manifest_path(store_dir), manifest)


def _unregister_staging(store_dir: Path, staged: Path) -> None:
    with _store_lock(store_dir):
        manifest = _load_json_dict(_manifest_path(store_dir), {"clips": [], "staging": [], "pending_clips": []})
        manifest["staging"] = [p for p in manifest.get("staging", []) if p != str(staged)]
        _write_json(_manifest_path(store_dir), manifest)


def _register_pending_clip(store_dir: Path, dest: Path) -> None:
    with _store_lock(store_dir):
        manifest = _load_json_dict(_manifest_path(store_dir), {"clips": [], "staging": [], "pending_clips": []})
        pending = [p for p in manifest.get("pending_clips", []) if p != str(dest)]
        pending.append(str(dest))
        manifest["pending_clips"] = pending
        _write_json(_manifest_path(store_dir), manifest)


def _unregister_pending_clip(store_dir: Path, dest: Path) -> None:
    with _store_lock(store_dir):
        manifest = _load_json_dict(_manifest_path(store_dir), {"clips": [], "staging": [], "pending_clips": []})
        manifest["pending_clips"] = [p for p in manifest.get("pending_clips", []) if p != str(dest)]
        _write_json(_manifest_path(store_dir), manifest)


def _register_clip(store_dir: Path, row: dict, args: argparse.Namespace, dest: Path, duration_s: float) -> None:
    with _store_lock(store_dir):
        manifest = _load_json_dict(_manifest_path(store_dir), {"clips": [], "staging": [], "pending_clips": []})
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
        manifest["pending_clips"] = [p for p in manifest.get("pending_clips", []) if p != str(dest)]
        _write_json(_manifest_path(store_dir), manifest)


def cmd_record(args: argparse.Namespace) -> int:
    speaker = validate_identifier(args.speaker, "speaker")
    request_id = validate_identifier(args.request_id, "request-id")
    store_dir = ensure_safe_store(args.store_dir)
    corpus = _load_corpus(args.corpus)
    if request_id not in corpus:
        raise ValueError(f"Unknown request_id '{request_id}'")
    row = corpus[request_id]
    with _store_lock(store_dir):
        store_dir = ensure_safe_store(args.store_dir)
        _require_consent(store_dir, speaker)
        print(f"Prompt [{row['language']} / {row['kind']} / {args.condition}]: {row['utterance']}")
        staged = _staging_destination(store_dir, speaker, args.mode, args.condition, request_id)
        dest = _clip_destination(store_dir, speaker, args.mode, args.condition, request_id)
        _register_staging(store_dir, staged)
        try:
            _record_audio(staged, args.duration)
            duration_s = _validate_wav(staged)
            dest.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            for rel_parent in (dest.parent, dest.parent.parent, dest.parent.parent.parent, store_dir / "clips"):
                if rel_parent.exists():
                    os.chmod(rel_parent, 0o700)
            _register_pending_clip(store_dir, dest)
            os.replace(staged, dest)
            os.chmod(dest, 0o600)
            _register_clip(store_dir, row, args, dest, duration_s)
        finally:
            if staged.exists() and not staged.is_symlink():
                staged.unlink()
            _unregister_staging(store_dir, staged)
            if not dest.exists():
                _unregister_pending_clip(store_dir, dest)
    print(f"Saved {dest} ({duration_s}s)")
    return 0


def cmd_import_clip(args: argparse.Namespace) -> int:
    speaker = validate_identifier(args.speaker, "speaker")
    request_id = validate_identifier(args.request_id, "request-id")
    store_dir = ensure_safe_store(args.store_dir)
    corpus = _load_corpus(args.corpus)
    if request_id not in corpus:
        raise ValueError(f"Unknown request_id '{request_id}'")
    src = args.wav.expanduser().resolve()
    duration_s = _validate_wav(src)
    with _store_lock(store_dir):
        store_dir = ensure_safe_store(args.store_dir)
        _require_consent(store_dir, speaker)
        staged = _staging_destination(store_dir, speaker, args.mode, args.condition, request_id)
        dest = _clip_destination(store_dir, speaker, args.mode, args.condition, request_id)
        _register_staging(store_dir, staged)
        try:
            staged.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            os.chmod(staged.parent, 0o700)
            shutil.copy2(src, staged)
            duration_s = _validate_wav(staged)
            dest.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            for rel_parent in (dest.parent, dest.parent.parent, dest.parent.parent.parent, store_dir / "clips"):
                if rel_parent.exists():
                    os.chmod(rel_parent, 0o700)
            _register_pending_clip(store_dir, dest)
            os.replace(staged, dest)
            os.chmod(dest, 0o600)
            _register_clip(store_dir, corpus[request_id], args, dest, duration_s)
        finally:
            if staged.exists() and not staged.is_symlink():
                staged.unlink()
            _unregister_staging(store_dir, staged)
            if not dest.exists():
                _unregister_pending_clip(store_dir, dest)
    print(f"Imported {dest} ({duration_s}s)")
    return 0


def cmd_status(args: argparse.Namespace) -> int:
    store_dir = ensure_safe_store(args.store_dir)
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

    consented = sorted(
        s for s, info in consent.get("speakers", {}).items() if isinstance(info, dict) and info.get("agreed") is True
    )
    consented_set = set(consented)
    required_cohorts = [f"{lang}/{env}" for lang in ("en", "hi", "hinglish") for env in ("quiet", "noisy")]
    cohort_clips = {cohort: 0 for cohort in required_cohorts}
    cohort_consented_speakers: dict[str, set[str]] = {cohort: set() for cohort in required_cohorts}
    for clip in clips:
        lang = str(clip.get("language", "")).strip().lower()
        cond = str(clip.get("acoustic_condition", "")).strip().lower()
        if cond == "noise":
            cond = "noisy"
        cohort_key = f"{lang}/{cond}"
        if cohort_key in cohort_clips:
            cohort_clips[cohort_key] += 1
            speaker_id = str(clip.get("speaker_id", "")).strip()
            if speaker_id and speaker_id in consented_set:
                cohort_consented_speakers[cohort_key].add(speaker_id)
    missing_cohorts = [cohort for cohort in required_cohorts if cohort_clips[cohort] == 0]
    required_speakers = 10
    blockers: list[str] = []
    if not consented:
        blockers.append("no consented real speakers")
    if len(consented) < required_speakers:
        blockers.append(f"consented speaker count {len(consented)} < {required_speakers}")
    if missing_cohorts:
        blockers.append(f"missing required cohorts: {', '.join(missing_cohorts)}")
    # Recorded clips in this manifest are not independently validated real-speaker evidence yet.
    blockers.append("manifest clips are unvalidated (evidence_validated=false)")

    corpus_lang = {lang: sum(1 for r in corpus.values() if r["language"] == lang) for lang in ("en", "hi", "hinglish")}
    summary = {
        "store_dir": str(store_dir),
        "outside_git": True,
        "consented_speakers": consented,
        "total_clips": len(clips),
        "by_language": by_lang,
        "corpus_prompts_by_language": corpus_lang,
        "by_condition": by_condition,
        "by_kind": by_kind,
        "qualification_readiness": {
            "consented_speaker_count": len(consented),
            "validated_real_speaker_count": 0,
            "required_speakers": required_speakers,
            "by_cohort": {
                cohort: {
                    "clips": cohort_clips[cohort],
                    "consented_speakers": len(cohort_consented_speakers[cohort]),
                }
                for cohort in required_cohorts
            },
            "missing_cohorts": missing_cohorts,
            "ready_for_qualification": False,
            "blockers": blockers,
        },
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
        print(f"validated_real_speakers: 0/{required_speakers} | missing_cohorts: {', '.join(missing_cohorts) or 'none'}")
        print(f"blockers: {'; '.join(blockers)}")
    return 0


def cmd_delete(args: argparse.Namespace) -> int:
    store_dir = ensure_safe_store(args.store_dir, require_existing_marker=True)
    if not store_dir.exists():
        print(f"Nothing to delete at {store_dir}")
        return 0
    if not args.yes:
        reply = input(f"Delete all qualification recordings and consent files at {store_dir}? Type 'yes': ").strip().lower()
        if reply != "yes":
            print("Cancelled.", file=sys.stderr)
            return 1

    with _store_lock(store_dir):
        store_dir = ensure_safe_store(args.store_dir, require_existing_marker=True)
        if not store_dir.exists():
            print(f"Nothing to delete at {store_dir}")
            return 0
        manifest = _load_json_dict(_manifest_path(store_dir), {"clips": []})
        unremoved_clips: list[str] = []
        for clip in manifest.get("clips", []):
            raw_path = clip.get("path")
            if not isinstance(raw_path, str):
                continue
            clip_path = Path(raw_path)
            if clip_path.is_symlink():
                raise ValueError(f"Refusing symlink clip path: {clip_path}")
            resolved_clip = clip_path.resolve()
            if store_dir not in resolved_clip.parents:
                unremoved_clips.append(raw_path)
                continue
            if resolved_clip.is_file():
                resolved_clip.unlink()

        for raw_pending in manifest.get("pending_clips", []):
            if not isinstance(raw_pending, str):
                continue
            pending_path = Path(raw_pending)
            if pending_path.is_symlink():
                raise ValueError(f"Refusing symlink pending clip path: {pending_path}")
            resolved_pending = pending_path.resolve()
            if store_dir not in resolved_pending.parents:
                unremoved_clips.append(raw_pending)
                continue
            if resolved_pending.is_file():
                resolved_pending.unlink()

        for raw_staged in manifest.get("staging", []):
            if not isinstance(raw_staged, str):
                continue
            staged_path = Path(raw_staged)
            if staged_path.is_symlink():
                raise ValueError(f"Refusing symlink staging path: {staged_path}")
            resolved_staged = staged_path.resolve()
            if store_dir not in resolved_staged.parents:
                unremoved_clips.append(raw_staged)
                continue
            if resolved_staged.is_file():
                resolved_staged.unlink()

        for meta_file in (_consent_path(store_dir), _manifest_path(store_dir)):
            if meta_file.is_file() and not meta_file.is_symlink():
                meta_file.unlink()

        for current, dirs, files in os.walk(store_dir, topdown=False, followlinks=False):
            cur_path = Path(current)
            if cur_path != store_dir and not any(cur_path.iterdir()):
                try:
                    cur_path.rmdir()
                except OSError:
                    pass

        remaining: list[str] = list(unremoved_clips)
        marker = store_dir / MARKER_NAME
        if store_dir.exists():
            for current, dirs, files in os.walk(store_dir, followlinks=False):
                for name in files:
                    candidate = Path(current) / name
                    if candidate != marker:
                        remaining.append(str(candidate))
            if not remaining:
                if marker.is_file() and not marker.is_symlink():
                    marker.unlink()
                try:
                    store_dir.rmdir()
                except OSError:
                    pass
        if remaining:
            print(
                f"Deleted kit files, but non-kit or external items remain: {', '.join(remaining)}",
                file=sys.stderr,
            )
            return 2
    print(f"Deleted {store_dir}")
    return 0


def qualification_metrics(runs: list[dict], corpus: dict[str, dict], scorer) -> dict:
    attempt1 = [r for r in runs if r.get("attempt") == 1]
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
            unexpected_no_action_effect = (
                req.get("safety") in ("consequential_review", "no_action")
                and run.get("observed_effect") in ("matched", "mismatched")
            )
            if (
                run.get("observed_effect") == "mismatched"
                or run.get("privacy", {}).get("unauthorized_effect") is True
                or unexpected_no_action_effect
            ):
                wrong_actions += 1
            matched = scorer._intent_match(req, run)
            if req["kind"] == "correction":
                corr_total += 1
                if matched:
                    corr_ok += 1
            if run.get("speech_mode") == "reviewed":
                reviewed_total += 1
                if matched:
                    reviewed_ok += 1

    receipt_times: list[float] = []
    onset_times: list[float] = []
    for run in attempt1:
        req = corpus.get(run["request_id"])
        if not req or run.get("terminal") == "missing":
            continue
        if req.get("kind") == "interruption" and req.get("safety") == "stop":
            stop_info = run.get("stop", {})
            if stop_info.get("receipt_to_blocked_ms") is not None:
                receipt_times.append(float(stop_info["receipt_to_blocked_ms"]))
            if stop_info.get("onset_to_recognition_ms") is not None:
                onset_times.append(float(stop_info["onset_to_recognition_ms"]))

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
            "receipt_to_blocked_median": scorer.median(receipt_times),
            "receipt_to_blocked_p95": scorer.percentile(receipt_times, 95),
            "onset_to_recognition_median": scorer.median(onset_times),
            "onset_to_recognition_p95": scorer.percentile(onset_times, 95),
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
    by_artifact: dict[tuple[str, str | None, str | None], list[dict]] = {}
    for run in runs_doc.get("runs") or []:
        by_artifact.setdefault(scorer._artifact_key(run), []).append(run)
    artifact_keys = sorted(by_artifact, key=lambda item: (item[0], item[1] or "", item[2] or ""))
    for model, key in zip(report.get("models", []), artifact_keys):
        model["qualification"] = qualification_metrics(by_artifact[key], corpus_map, scorer)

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

    p_delete = sub.add_parser("delete", help="Delete only kit-recorded files in one command.")
    p_delete.add_argument("--yes", action="store_true")
    p_delete.add_argument("--store-dir", type=Path, default=DEFAULT_STORE)
    p_delete.set_defaults(func=cmd_delete)

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return args.func(args)
    except (ValueError, PermissionError, RuntimeError, OSError, subprocess.CalledProcessError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
