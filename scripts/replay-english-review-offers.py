#!/usr/bin/env python3
"""Count possible local draft offers on a preserved English continuous journal."""

import argparse
import asyncio
import hashlib
import json
from collections import Counter
from pathlib import Path

from canopy_brain.audio import STTResult
from canopy_brain.audio.stream import VoiceInput
from canopy_brain.live import LiveSession, Subgoal
from canopy_brain.whisper_model import BASE

ROOT = Path(__file__).resolve().parents[1]
CORPUS = ROOT / "benchmarks/voice-trials-v13/corpus.json"
FRAME_BYTES = 960
EXPECTED_APPS = {
    "Calculator": "open_calculator", "Finder": "open_finder", "Notes": "open_notes",
    "Preview": "open_preview", "Safari": "open_safari", "TextEdit": "open_textedit",
}


class RecordedRecognition:
    def __init__(self, record):
        self.record = record

    async def transcribe(self, pcm, **kwargs):
        return STTResult(self.record["text"], "en", 0, "whisper.cpp", False, self.record["confidence"])


async def replay(pcm, recorded, *, correction):
    live = LiveSession()
    live.start()
    if correction:
        live.begin_goal([Subgoal("read", "find", "Notes", "Meeting {date}")], date="Monday")

    offers = []

    async def offer(command):
        offers.append(command)
        return True

    async def ignore(*args):
        pass

    voice = VoiceInput(live, on_command=ignore, on_error=ignore, on_interrupt=ignore,
                       on_draft_offer=offer, stt=RecordedRecognition(recorded), local_only=True)
    voice.start("en")
    try:
        for seq, offset in enumerate(range(0, len(pcm), FRAME_BYTES), 1):
            voice.feed(seq, pcm[offset:offset + FRAME_BYTES])
            await asyncio.sleep(0)
        await asyncio.gather(*voice._jobs)
    finally:
        await voice.stop()
    if len(offers) > 1:
        raise ValueError("Unexpected multiple offers for one fixture")
    return offers[0] if offers else None


def expected_command(request):
    if request["intent"] == "open_app":
        return EXPECTED_APPS.get(request["target_app"])
    if request["intent"] == "scroll":
        return "scroll_" + request["critical_arguments"]["direction"]
    return None


async def analyze(journal, pcm_bank):
    rows = [json.loads(line) for line in journal.read_text().splitlines()]
    metadata = rows[0]
    if (metadata.get("schema") != "canopy.english-voice-fixtures.v1"
            or metadata.get("model_sha256") != BASE.sha256
            or metadata.get("helper_signature") != "codesign_strict_pass"
            or metadata.get("corpus_sha256") != hashlib.sha256(CORPUS.read_bytes()).hexdigest()):
        raise ValueError("Expected the original pinned English fixture journal")
    requests = {req["id"]: req for req in json.loads(CORPUS.read_text())["requests"] if req["language"] == "en"}
    results = []
    seen = set()
    for row in rows:
        if row["kind"] != "attempt":
            continue
        if row["speech_mode_fixture"] != "continuous" or row["observed_native_effect"] is not None:
            raise ValueError("Only isolated continuous attempts can be replayed")
        request, condition = row["request_id"], row["acoustic_condition_fixture"]
        cell = (request, condition)
        if request not in requests or condition not in {"quiet", "noise"} or cell in seen:
            raise ValueError("Unexpected or duplicate fixture")
        seen.add(cell)
        pcm = (pcm_bank / f"{request}-{condition}.pcm").read_bytes()
        if not pcm or len(pcm) % 2 or hashlib.sha256(pcm).hexdigest() != row["pcm_sha256"]:
            raise ValueError(f"PCM differs from paired fixture {cell}")
        recorded = row["recognitions"]
        if len(recorded) != 1 or "text" not in recorded[0]:
            raise ValueError(f"Expected one captured recognition for {cell}")
        command = await replay(pcm, recorded[0], correction=requests[request]["kind"] == "correction")
        if command:
            results.append({"request": request, "condition": condition, "offer": command,
                            "matches_expected_command": command == expected_command(requests[request])})
    if len(seen) != 60 or rows[-1].get("cells_attempted") != 60:
        raise ValueError("Expected all 60 continuous fixture cells")
    return {"continuous_cells": len(seen), "reviewed_cells_not_applicable": 60,
            "offers": dict(Counter("matching" if row["matches_expected_command"] else "different" for row in results)),
            "details": results}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--journal", required=True, type=Path)
    parser.add_argument("--pcm-bank", required=True, type=Path)
    args = parser.parse_args()
    print(json.dumps(asyncio.run(analyze(args.journal, args.pcm_bank)), indent=2, sort_keys=True))
