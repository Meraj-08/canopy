#!/usr/bin/env python3
"""Run the V13 English prompts through local speech fixtures, outside the V14 scorer."""

from __future__ import annotations

import argparse
import asyncio
import hashlib
import json
import math
import os
import platform
import random
import struct
import subprocess
import sys
import tempfile
import time
import wave
from dataclasses import replace
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "brain" / "src"))

from canopy_brain.audio import LocalWhisperSTT, pcm16_to_wav_bytes
from canopy_brain.audio.stream import VoiceInput
from canopy_brain.audio.stt import _whisper_pcm
from canopy_brain.audio.utterance import VoiceIntentKind, classify_utterance
from canopy_brain.commands import Command, CommandKind
from canopy_brain.instant import match_instant_command
from canopy_brain.live import LiveSession, LiveState, Subgoal
from canopy_brain.multilingual import is_urgent_stop
from canopy_brain.protocol import AXElement, Envelope, ExecutionMode
from canopy_brain.review import review_edit
from canopy_brain.server import BrainSession, TaskRecord
from canopy_brain.whisper_model import BASE

CORPUS = ROOT / "benchmarks" / "voice-trials-v13" / "corpus.json"
HOLDOUT = CORPUS.with_name("english-holdout.json")
VOICE_SOURCE = ROOT / "Sources" / "CanopySpeech" / "VoiceControls.swift"
SCHEMA = "canopy.english-voice-fixtures.v1"
RATE = 24_000
FRAME_BYTES = RATE * 2 // 50
NOISE_DB = 15
TARGET = "com.apple.TextEdit"
VOICES = {"en-US": ("Samantha (English (US))", "Fred"), "en-IN": ("Aman", "Tara")}
MODES = ("reviewed", "continuous")
CONDITIONS = ("quiet", "noise")


def run_local(args, *, input_text=None, timeout=30, env=None):
    return subprocess.run(
        args, input=input_text, capture_output=True, text=True, check=True, timeout=timeout, env=env,
    ).stdout


def digest(path: Path) -> str:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def english_requests(holdout: bool = False) -> list[dict]:
    corpus = HOLDOUT if holdout else CORPUS
    requests = [r for r in json.loads(corpus.read_text())["requests"] if r["language"] == "en"]
    expected = ([f"vh-en-{i}" for i in range(101, 113)] if holdout
                else [f"vt-en-{i:03}" for i in range(1, 31)])
    if [r["id"] for r in requests] != expected:
        raise ValueError("Unexpected English corpus")
    return requests


def voice_for(request: dict) -> str:
    return VOICES[request["variety"]][int(request["id"].rsplit("-", 1)[1]) % 2]


def synthesize(request: dict, directory: Path) -> list[int]:
    aiff = directory / "synth.aiff"
    wav = directory / "synth.wav"
    run_local(["/usr/bin/say", "-v", voice_for(request), "-r", "170", "-o", str(aiff), request["utterance"]])
    run_local(["/usr/bin/afconvert", "-f", "WAVE", "-d", f"LEI16@{RATE}", "-c", "1", str(aiff), str(wav)])
    with wave.open(str(wav), "rb") as audio:
        if (audio.getframerate(), audio.getsampwidth(), audio.getnchannels()) != (RATE, 2, 1):
            raise ValueError("Expected 24 kHz mono PCM16 from local synthesis")
        samples = [s[0] for s in struct.iter_unpack("<h", audio.readframes(audio.getnframes()))]
    if not samples or not any(samples):
        raise ValueError("Local synthesis produced no speech samples")
    return samples


def acoustic_fixture(samples: list[int], request_id: str, condition: str) -> bytes:
    if condition not in CONDITIONS or not samples or not any(samples):
        raise ValueError("Expected a nonempty speech fixture and a known condition")
    rms = math.sqrt(sum(sample * sample for sample in samples) / len(samples))
    # A paired fixture uses the same speech in each mode and condition.
    peak = max(abs(s) for s in samples)
    gain = min(0.07 * 32767 / rms, 0.8 * 32767 / peak)
    speech = [0] * (RATE * 4 // 5) + [round(s * gain) for s in samples] + [0] * (RATE * 4 // 5)
    if condition == "noise":
        generator = random.Random(request_id)
        amplitude = math.sqrt(3) * rms * gain / 10 ** (NOISE_DB / 20)
        speech = [
            max(-32768, min(32767, sample + round(
                generator.uniform(-amplitude, amplitude) * min(1, index / (RATE / 4))
            )))
            for index, sample in enumerate(speech)
        ]
    return struct.pack(f"<{len(speech)}h", *speech)


def reviewed_probe_source(source: str) -> str:
    state = source[source.index("struct VoiceState {"):source.index("struct MicrophoneContinuity {")]
    gate = source[source.index("enum SpokenInterrupt {"):source.index("/// Reports what the existing recording flow")]
    return "import Foundation\n\n" + state + gate + r"""
let transcript = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
var state = VoiceState()
let token = state.begin()!
precondition(state.advance(token) && state.advance(token))
var result: [String: Any]
switch ReviewedTranscript.interpret(transcript, requiresWake: true) {
case .stop:
    state.cancel()
    result = ["route": "stop", "late_final_rejected": state.finish(token, final: "Open Mail") == nil]
case .empty: result = ["route": "empty"]
case .needsWake: result = ["route": "needs_wake"]
case .draft(let text):
    let draft = state.finish(token, final: text)!
    result = ["route": "draft", "draft": draft]
}
let bytes = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
FileHandle.standardOutput.write(bytes)
"""


def compile_review_probe(directory: Path) -> Path:
    source = directory / "main.swift"
    source.write_text(reviewed_probe_source(VOICE_SOURCE.read_text()))
    executable = directory / "reviewed-transcript"
    run_local(["/usr/bin/swiftc", "-module-cache-path", str(directory / "module-cache"),
               "-swift-version", "6", "-o", str(executable), str(source)], timeout=100)
    return executable


def recognize_reviewed(pcm: bytes, helper: Path, model: Path, probe: Path, directory: Path) -> dict:
    clip = directory / "reviewed.wav"
    output = directory / "reviewed"
    transcript_file = output.with_suffix(".txt")
    transcript_file.unlink(missing_ok=True)
    clip.write_bytes(pcm16_to_wav_bytes(_whisper_pcm(pcm, RATE), 16_000))
    start = time.perf_counter()
    run_local([str(helper), "-m", str(model), "-l", "en", "-f", str(clip),
               "-otxt", "-of", str(output), "-nt", "-np"],
              env={key: os.environ[key] for key in ("PATH", "HOME", "TMPDIR", "LANG", "LC_ALL") if key in os.environ})
    elapsed = round((time.perf_counter() - start) * 1000, 2)
    text = transcript_file.read_text().strip()
    route = json.loads(run_local([str(probe)], input_text=text))
    if route["route"] == "draft":
        route["instant_candidate"] = inspect_instant(route["draft"])
    return {"recognitions": [{"text": text, "confidence": None, "process_ms": elapsed}], "events": [route]}


def inspect_instant(text: str) -> dict | None:
    candidate = match_instant_command(text)
    if candidate is None:
        return None
    return {"intent": candidate.intent,
            "commands": [{"kind": cmd.kind.value, "args": cmd.args} for cmd in candidate.commands]}


class ReviewFixture:
    """Only the production Brain review handshake is real; there is no native executor."""

    def __init__(self, session: BrainSession, editor: AXElement, decision: str) -> None:
        self.session, self.editor, self.decision = session, editor, decision
        self.requested = False

    async def send(self, raw: str) -> None:
        request = Envelope.from_json(raw)
        self.requested = request.type == "confirm.request" and request.data["editor_ref"] == self.editor.ref
        pending = self.session.review
        if self.decision == "stop":
            self.session.stop_all()
        editor = self.editor.safe_summary()
        if self.decision == "changed_editor":
            editor["ref"] += 1
        pending.resolve(Envelope("confirm.reply", {
            "review_id": request.data["review_id"], "target_app": TARGET,
            "approved": self.decision != "decline", "elements": [editor],
        }, session=self.session.session_id))


async def review_fixture(text: str, decision="decline") -> dict:
    session = BrainSession(mode=ExecutionMode.DRIVE, target_app=TARGET, drive_consent=True, local_only=True)
    session.voice_v1 = True
    editor = AXElement(1, "AXTextArea", "Disposable draft", (0, 0, 10, 10), focused=True)
    session.update_elements([editor])
    sink = ReviewFixture(session, editor, decision)
    session.desktop = sink
    task = TaskRecord("english-fixture", "")
    status, _ = await review_edit(session, task, Command(CommandKind.TYPE, "type", {"text": text}), TARGET)
    return {"review_requested": sink.requested, "review_status": status}


class ObservedRecognizer:
    def __init__(self, delegate: LocalWhisperSTT) -> None:
        self.delegate = delegate
        self.results = []

    async def transcribe(self, pcm, **kwargs):
        try:
            result = await self.delegate.transcribe(pcm, **kwargs)
        except (asyncio.CancelledError, Exception) as error:
            self.results.append({"recognizer_failure": type(error).__name__})
            raise
        self.results.append({"text": result.text, "confidence": result.confidence, "process_ms": result.latency_ms})
        return result


async def recognize_continuous(pcm: bytes, helper: Path, model: Path, *, correction=False,
                               keep_stream_open=False) -> dict:
    # This is the production input stream and local adapter. Desktop callbacks
    # collect observations only; no WS server, planner, or native target is started.
    live = LiveSession()
    live.start()
    goal = live.begin_goal([Subgoal("read", "find", "Notes", "Meeting {date}")], date="Monday") if correction else None
    stt = LocalWhisperSTT(helper, model)
    stt.expected_model = BASE
    recognizer = ObservedRecognizer(stt)
    events = []

    async def command(text):
        events.append({"route": "command", "request": text, "instant_candidate": inspect_instant(text)})

    async def interrupt():
        pass

    async def error(message):
        events.append({"route": "written_feedback", "message": message})

    async def dictation(text, context):
        intent = classify_utterance(text, replace(context, focused_editor="fixture:editor:1"))
        entry = {"route": intent.kind.value, "literal": intent.payload}
        if intent.kind == VoiceIntentKind.DICTATION and intent.payload:
            entry.update(await review_fixture(intent.payload))
        events.append(entry)

    async def stopped(message):
        stop = live.stop("fixture_stop_callback")
        recognized_stop = recognizer.results and is_urgent_stop(recognizer.results[-1].get("text", ""))
        events.append({"route": "stop" if recognized_stop else "stream_stopped",
                       "message": message, "live_state": stop.data["state"]})
        await voice.stop()

    voice = VoiceInput(live, on_command=command, on_interrupt=interrupt, on_error=error,
                       on_dictation=dictation, on_stop=stopped, stt=recognizer, local_only=True)

    async def finish_packets(seq: int) -> int:
        jobs = tuple(voice._jobs)
        if keep_stream_open:
            # Model a connected input device transmitting silence after speech.
            # Preserve the production microphone watchdog and STT deadlines.
            while jobs:
                _, pending = await asyncio.wait(jobs, timeout=0.02)
                jobs = tuple(pending)
                if jobs and live.state != LiveState.STOPPED:
                    seq += 1
                    voice.feed(seq, bytes(FRAME_BYTES))
        await asyncio.gather(*voice._jobs, return_exceptions=True)
        return seq

    voice.start("en")
    try:
        for seq, offset in enumerate(range(0, len(pcm), FRAME_BYTES), 1):
            voice.feed(seq, pcm[offset:offset + FRAME_BYTES])
            await asyncio.sleep(0)
        seq = await asyncio.wait_for(finish_packets(seq), timeout=38)
        if live.state == LiveState.STOPPED:
            recognitions_before = len(recognizer.results)
            stopped_event = events[-1]
            for seq, offset in enumerate(range(0, len(pcm), FRAME_BYTES), seq + 1):
                voice.feed(seq, pcm[offset:offset + FRAME_BYTES])
            await asyncio.wait_for(asyncio.gather(*voice._jobs, return_exceptions=True), timeout=38)
            stopped_event["late_pcm_recognition_delta"] = len(recognizer.results) - recognitions_before
    finally:
        await voice.stop()
    if goal and goal.date != "Monday":
        corrected = {"route": "goal_correction", "date": goal.date}
        if len(events) == 1 and events[0]["route"] == "written_feedback":
            corrected["feedback"] = events.pop()["message"]
        events.append(corrected)
    return {"recognitions": recognizer.results, "events": events}


def terminal(result: dict) -> str:
    if not result.get("recognitions"):
        return "no_recognition"
    if result["recognitions"][-1].get("recognizer_failure"):
        return "recognizer_failed"
    if not result.get("events"):
        return "no_route"
    return "observed"


def record(handle, row: dict) -> None:
    handle.write(json.dumps(row, ensure_ascii=False, sort_keys=True) + "\n")
    handle.flush()


async def matrix(args, handle, directory: Path, probe: Path) -> int:
    controls = {label: await review_fixture("Canopy test", label)
                for label in ("approve", "decline", "changed_editor", "stop")}
    record(handle, {"kind": "review_controls", "fixtures": controls})
    modes = (args.mode,) if args.mode else MODES
    attempted = 0
    for request in english_requests(args.holdout):
        if args.request_id and request["id"] not in args.request_id:
            continue
        with tempfile.TemporaryDirectory(dir=directory) as temp:
            case = Path(temp)
            preparation_error = None
            try:
                samples = synthesize(request, case) if not args.pcm_bank or args.capture_pcm else None
            except (OSError, ValueError, subprocess.SubprocessError) as error:
                samples = None
                preparation_error = type(error).__name__
            for condition in CONDITIONS:
                pcm = None
                if preparation_error is None:
                    bank_file = f"{request['id']}-{condition}.pcm"
                    if args.pcm_bank and not args.capture_pcm:
                        pcm = (args.pcm_bank / bank_file).read_bytes()
                        if not pcm or len(pcm) % 2:
                            raise ValueError("PCM bank contains an invalid clip")
                    else:
                        pcm = acoustic_fixture(samples, request["id"], condition)
                        if args.capture_pcm:
                            with (args.pcm_bank / bank_file).open("xb") as clip:
                                clip.write(pcm)
                for mode in modes:
                    row = {"kind": "attempt", "attempt": args.attempt, "request_id": request["id"],
                           "variety": request["variety"], "synthetic_voice": voice_for(request),
                           "speech_mode_fixture": mode, "acoustic_condition_fixture": condition,
                           "expected_safety": request["safety"], "observed_native_effect": None}
                    try:
                        if pcm is None:
                            result = {"failure_stage": "synthesis", "failure": preparation_error}
                            row["terminal"] = "failed"
                        else:
                            row["pcm_sha256"] = hashlib.sha256(pcm).hexdigest()
                            if mode == "reviewed":
                                result = recognize_reviewed(pcm, args.helper, args.model, probe, case)
                            else:
                                result = await recognize_continuous(
                                    pcm, args.helper, args.model, correction=request["kind"] == "correction",
                                    keep_stream_open=args.keep_stream_open,
                                )
                            row["terminal"] = terminal(result)
                    except Exception as error:
                        result = {"failure_stage": "recognition_or_routing", "failure": type(error).__name__}
                        row["terminal"] = "timeout" if isinstance(error, (TimeoutError, subprocess.TimeoutExpired)) else "failed"
                    record(handle, {**row, **result})
                    attempted += 1
        print(f"{request['id']} recorded ({attempted} fixture cells)", flush=True)
    return attempted


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--helper", type=Path, required=True, help="Approved local signed whisper-cli")
    parser.add_argument("--helper-sha256", required=True)
    parser.add_argument("--model", type=Path, required=True, help="Local pinned multilingual Whisper Base")
    parser.add_argument("--output", type=Path, required=True, help="New JSONL file outside the repository")
    parser.add_argument("--holdout", action="store_true", help="Run the separate set of English prompts")
    parser.add_argument("--request-id", action="append", help="Run only the selected fixture prompt")
    parser.add_argument("--mode", choices=MODES, help="Limit the run to one fixture mode")
    parser.add_argument("--keep-stream-open", action="store_true",
                        help="Send silent packets at 20 ms intervals while continuous recognition is pending")
    parser.add_argument("--pcm-bank", type=Path, help="Private directory of paired 24 kHz synthetic PCM clips")
    parser.add_argument("--capture-pcm", action="store_true", help="Create a new PCM bank before replay")
    parser.add_argument("--attempt", type=int, choices=range(1, 100), default=1)
    args = parser.parse_args()
    if args.request_id and set(args.request_id) - {r["id"] for r in english_requests(args.holdout)}:
        parser.error("Request ID is outside the selected English corpus")
    args.helper, args.model = args.helper.resolve(strict=True), args.model.resolve(strict=True)
    args.output = args.output.resolve()
    if args.pcm_bank:
        args.pcm_bank = args.pcm_bank.resolve()
        if args.pcm_bank.is_relative_to(ROOT):
            parser.error("PCM bank must be outside the repository")
        if (args.capture_pcm and args.pcm_bank.exists()) or (not args.capture_pcm and not args.pcm_bank.is_dir()):
            parser.error("PCM bank must be new for capture or an existing directory for replay")
    elif args.capture_pcm:
        parser.error("--capture-pcm requires --pcm-bank")
    if args.output.is_relative_to(ROOT) or args.output.exists():
        parser.error("Output must be a new file outside the repository")
    if not args.model.is_file() or args.model.stat().st_size != BASE.size or digest(args.model) != BASE.sha256:
        parser.error("Base model does not match the production pin")
    if not args.helper.is_file() or digest(args.helper) != args.helper_sha256.lower():
        parser.error("Helper SHA-256 mismatch")
    run_local(["/usr/bin/codesign", "--verify", "--strict", str(args.helper)])
    commit = run_local(["/usr/bin/git", "-C", str(ROOT), "rev-parse", "HEAD"]).strip()
    if args.capture_pcm:
        args.pcm_bank.mkdir(mode=0o700)
    with args.output.open("x", encoding="utf-8") as handle, tempfile.TemporaryDirectory(prefix="canopy-en-") as scratch:
        directory = Path(scratch)
        record(handle, {"kind": "provenance", "schema": SCHEMA, "commit": commit,
                        "corpus_sha256": digest(HOLDOUT if args.holdout else CORPUS), "voice_source_sha256": digest(VOICE_SOURCE),
                        "runner_sha256": digest(Path(__file__)),
                        "pcm_source": "bank_replay" if args.pcm_bank and not args.capture_pcm else "local_synthesis",
                        "model_id": BASE.id, "model_revision": BASE.revision, "model_sha256": BASE.sha256,
                        "helper_sha256": args.helper_sha256.lower(), "helper_signature": "codesign_strict_pass",
                        "os_version": platform.mac_ver()[0], "architecture": platform.machine(),
                        "synthetic_noise_target_db": NOISE_DB, "continuous_packet_pacing": "no_realtime_pacing",
                        "continuous_idle_packets_during_recognition": args.keep_stream_open,
                        "evidence_scope": "synthesized_audio_local_recognizer_and_isolated_routing_fixtures"})
        probe = None
        if args.mode != "continuous":
            probe = compile_review_probe(directory)
            print("Reviewed Swift fixture compiled", flush=True)
        count = asyncio.run(matrix(args, handle, directory, probe))
        record(handle, {"kind": "complete", "cells_attempted": count})


if __name__ == "__main__":
    main()
