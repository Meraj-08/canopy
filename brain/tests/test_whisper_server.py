"""Offline checks for the opt-in loopback whisper.cpp server adapter.

These tests use synthetic PCM and an in-process HTTP transport. They do not
open a microphone, start whisper-server, or contact a network service.
"""

from __future__ import annotations

import asyncio
import math
import os
import struct
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import httpx

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from canopy_brain.audio.stream import VoiceInput, configured_stt
from canopy_brain.audio.whisper_server import (
    _MAX_RESPONSE_BYTES,
    StaleWhisperResult,
    WhisperCppServerSTT,
    WhisperServerError,
    resolve_loopback_endpoint,
)
from canopy_brain.egress.policy import EgressPolicy
from canopy_brain.live import LiveSession, LiveState

URL = "http://127.0.0.1:8178/v1"
ENDPOINT = "http://127.0.0.1:8178/v1/audio/transcriptions"
NOTE = struct.pack("<480h", *(int(14000 * math.sin(i * math.pi / 40)) for i in range(480)))
QUIET = bytes(960)
SENTENCE = NOTE * 10 + QUIET * 26


def _pcm(sample_rate: int = 16_000) -> bytes:
    frames = sample_rate // 50
    return struct.pack(f"<{frames}h", *(int(8000 * math.sin(i * math.pi / 20)) for i in range(frames)))


def _verbose(text: str, language: str, probability: float, *, words: list[dict] | None = None) -> dict:
    spoken = words if words is not None else [{"word": text, "probability": probability}]
    return {
        "task": "transcribe",
        "language": language,
        "duration": 0.4,
        "text": text,
        "detected_language": language,
        "detected_language_probability": 0.99,
        "segments": [{
            "id": 0,
            "text": text,
            "tokens": [50364, 11],
            "avg_logprob": -0.01,
            "no_speech_prob": 0.01,
            "words": spoken,
        }],
    }


class EndpointTests(unittest.TestCase):
    def test_rebuilds_only_literal_loopback_endpoints(self) -> None:
        self.assertEqual(resolve_loopback_endpoint(URL), ENDPOINT)
        self.assertEqual(
            resolve_loopback_endpoint("http://127.0.0.1:8178/v1/"),
            ENDPOINT,
        )
        self.assertEqual(
            resolve_loopback_endpoint("http://[::1]:9000/v1/audio/transcriptions"),
            "http://[::1]:9000/v1/audio/transcriptions",
        )
        rejected = (
            "http://localhost:8178/v1",
            "https://127.0.0.1:8178/v1",
            "http://127.0.0.1/v1",
            "http://127.0.0.1:8178/v1?next=http://example.com",
            "http://127.0.0.1:8178/v1#frag",
            "http://user:pass@127.0.0.1:8178/v1",
            "http://8.8.8.8:8178/v1",
            "http://0.0.0.0:8178/v1",
            "http://127.0.0.2:8178/v1",
            "http://127.0.0.1:8178/inference",
            "http://[::ffff:127.0.0.1]:8178/v1",
            "http://127.0.0.1:8178/v1/audio/transcriptions/extra",
            "http://127.0.0.1:8178",
            "http://127.0.0.1:8178/",
            "http://[::1]:8178",
            "ws://127.0.0.1:8178/v1",
            "",
            "http://127.0.0.1:8178/v1/../v1",
        )
        for url in rejected:
            with self.subTest(url=url):
                with self.assertRaises(ValueError):
                    resolve_loopback_endpoint(url)


class ConfigTests(unittest.TestCase):
    def test_default_stays_on_whisper_cli_when_a_server_url_is_also_present(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            model = Path(directory, "model.bin")
            binary = Path(directory, "whisper-cli")
            model.write_bytes(b"model")
            binary.write_bytes(b"#!/bin/sh\n")
            binary.chmod(0o700)
            env = {
                "CANOPY_WHISPER_SERVER_URL": URL,
                "CANOPY_WHISPER_MODEL": str(model),
                "CANOPY_WHISPER_BIN": str(binary),
                "OPENAI_API_KEY": "sk-test",
                "HTTP_PROXY": "http://127.0.0.1:9",
            }
            with patch.dict(os.environ, env, clear=True):
                from canopy_brain.audio.stt import LocalWhisperSTT

                self.assertIsInstance(configured_stt(), LocalWhisperSTT)
                os.environ["CANOPY_STT"] = "local"
                self.assertIsInstance(configured_stt(), LocalWhisperSTT)

    def test_whisper_server_is_opt_in_and_does_not_fall_back(self) -> None:
        env = {
            "CANOPY_STT": "whisper-server",
            "CANOPY_WHISPER_SERVER_URL": URL,
            "OPENAI_API_KEY": "sk-test",
            "CANOPY_WHISPER_MODEL": "/tmp/not-used.bin",
            "CANOPY_WHISPER_BIN": "whisper-cli",
            "HTTP_PROXY": "http://example.invalid:9",
            "HTTPS_PROXY": "http://example.invalid:9",
            "ALL_PROXY": "http://example.invalid:9",
        }
        with patch.dict(os.environ, env, clear=True):
            selected = configured_stt(local_only=True)
            self.assertIsInstance(selected, WhisperCppServerSTT)
            self.assertEqual(selected.endpoint, ENDPOINT)
            self.assertIsInstance(
                configured_stt(egress=EgressPolicy(local_only_mode=True)),
                WhisperCppServerSTT,
            )
            os.environ["CANOPY_WHISPER_SERVER_URL"] = "https://api.openai.com/v1"
            self.assertIsNone(configured_stt())
            os.environ["CANOPY_WHISPER_SERVER_URL"] = "http://localhost:8178/v1"
            self.assertIsNone(configured_stt())
            del os.environ["CANOPY_WHISPER_SERVER_URL"]
            self.assertIsNone(configured_stt())
            os.environ["CANOPY_STT"] = "openai"
            os.environ["CANOPY_WHISPER_SERVER_URL"] = URL
            from canopy_brain.audio.stt import OpenAIWhisperSTT

            self.assertIsInstance(configured_stt(), OpenAIWhisperSTT)
            self.assertIsNone(configured_stt(local_only=True))


class _TransportCase(unittest.IsolatedAsyncioTestCase):
    def setUp(self) -> None:
        self.requests: list[httpx.Request] = []

    def client(self, handler, *, timeout: float = 2.0) -> WhisperCppServerSTT:
        async def record(request: httpx.Request) -> httpx.Response:
            self.requests.append(request)
            return await handler(request)

        return WhisperCppServerSTT(URL, transport=httpx.MockTransport(record), timeout=timeout)


class TranscriptionTests(_TransportCase):
    async def test_english_and_hindi_selection_posts_16k_audio_without_credentials(self) -> None:
        async def handler(request: httpx.Request) -> httpx.Response:
            body = request.content
            if b'name="language"' in body and b"\r\nhi\r\n" in body:
                return httpx.Response(200, json=_verbose("कैनोपी, कैलकुलेटर खोलो", "hindi", 0.91))
            return httpx.Response(200, json=_verbose("Canopy, open Calculator", "english", 0.97))

        client = self.client(handler)
        english = await client.transcribe(_pcm(24_000), sample_rate=24_000, language_hint="en")
        hindi = await client.transcribe(_pcm(), sample_rate=16_000, language_hint="hi")

        self.assertEqual(english.text, "Canopy, open Calculator")
        self.assertEqual(english.language, "en")
        self.assertEqual(english.confidence, 0.97)
        self.assertEqual(english.backend, "whisper.cpp-server")
        self.assertFalse(english.partial)
        self.assertEqual(hindi.language, "hi")
        self.assertEqual(hindi.confidence, 0.91)
        self.assertEqual([str(request.url) for request in self.requests], [ENDPOINT, ENDPOINT])
        for request in self.requests:
            self.assertNotIn("authorization", {name.lower() for name in request.headers})
            self.assertIn(struct.pack("<I", 16_000), request.content)
            self.assertIn(b"RIFF", request.content)
            self.assertNotIn(b"sk-", request.content)
        self.assertIn(b'name="language"', self.requests[0].content)
        self.assertIn(b"\r\nen\r\n", self.requests[0].content)
        self.assertIn(b"verbose_json", self.requests[0].content)

    async def test_auto_omits_language_and_does_not_invent_confidence(self) -> None:
        async def handler(request: httpx.Request) -> httpx.Response:
            self.assertNotIn(b'name="language"', request.content)
            return httpx.Response(200, json={
                "text": "Canopy, open Calculator",
                "language": "english",
                "segments": [{
                    "text": "Canopy, open Calculator",
                    "tokens": [1, 2, 3],
                    "avg_logprob": -0.05,
                }],
                "detected_language_probability": 0.99,
            })

        result = await self.client(handler).transcribe(_pcm(), sample_rate=16_000, language_hint="auto")
        self.assertEqual(result.language, "en")
        self.assertIsNone(result.confidence)
        self.assertEqual(result.text, "Canopy, open Calculator")

    async def test_word_probability_uses_the_least_certain_word(self) -> None:
        async def handler(request: httpx.Request) -> httpx.Response:
            return httpx.Response(200, json=_verbose(
                "Canopy, open Calculator",
                "english",
                0.99,
                words=[
                    {"word": " Canopy", "probability": 0.99},
                    {"word": " open", "probability": 0.42},
                    {"word": " Calculator", "probability": 0.97},
                    {"word": "[_BEG_]", "probability": 0.01},
                ],
            ))

        result = await self.client(handler).transcribe(_pcm(), sample_rate=16_000, language_hint="en")
        self.assertEqual(result.confidence, 0.42)

    async def test_high_scores_that_omit_a_word_are_not_evidence(self) -> None:
        async def words(request: httpx.Request) -> httpx.Response:
            return httpx.Response(200, json=_verbose(
                "Canopy, open Calculator",
                "english",
                0.99,
                words=[
                    {"word": " Canopy", "probability": 0.99},
                    {"word": " open", "probability": 0.99},
                ],
            ))

        async def tokens(request: httpx.Request) -> httpx.Response:
            return httpx.Response(200, json={
                "text": "Canopy, open Calculator",
                "language": "english",
                "segments": [{"text": "Canopy, open Calculator", "tokens": [
                    {"text": " Canopy", "p": 0.99},
                    {"text": " open", "p": 0.99},
                ]}],
            })

        for handler in (words, tokens):
            result = await self.client(handler).transcribe(_pcm(), sample_rate=16_000, language_hint="en")
            self.assertEqual(result.text, "Canopy, open Calculator")
            self.assertIsNone(result.confidence)

    async def test_hindi_vowel_marks_distinguish_open_from_play(self) -> None:
        phrase = "कैनोपी, कैलकुलेटर खोलो"

        async def swapped(request: httpx.Request) -> httpx.Response:
            return httpx.Response(200, json=_verbose(
                phrase, "hindi", 0.99,
                words=[
                    {"word": " कैनोपी", "probability": 0.99},
                    {"word": " कैलकुलेटर", "probability": 0.99},
                    {"word": " खेलो", "probability": 0.99},
                ],
            ))

        async def swapped_tokens(request: httpx.Request) -> httpx.Response:
            return httpx.Response(200, json={
                "text": phrase,
                "language": "hindi",
                "segments": [{"text": phrase, "tokens": [
                    {"text": " कैनोपी", "p": 0.99},
                    {"text": " कैलकुलेटर", "p": 0.99},
                    {"text": " खेलो", "p": 0.99},
                ]}],
            })

        async def matched(request: httpx.Request) -> httpx.Response:
            return httpx.Response(200, json=_verbose(
                phrase, "hindi", 0.99,
                words=[
                    {"word": "कैनोपी,", "probability": 0.99},
                    {"word": " कैलकुलेटर", "probability": 0.99},
                    {"word": " खोलो", "probability": 0.97},
                ],
            ))

        for handler in (swapped, swapped_tokens):
            result = await self.client(handler).transcribe(_pcm(), sample_rate=16_000, language_hint="hi")
            self.assertEqual(result.text, phrase)
            self.assertIsNone(result.confidence)
        matched_result = await self.client(matched).transcribe(_pcm(), sample_rate=16_000, language_hint="hi")
        self.assertEqual(matched_result.confidence, 0.97)

    async def test_internal_newline_reaches_classification(self) -> None:
        spoken = "Canopy, open Calculator\nclose Safari"

        async def handler(request: httpx.Request) -> httpx.Response:
            return httpx.Response(200, json=_verbose(
                spoken, "english", 0.99,
                words=[
                    {"word": " Canopy", "probability": 0.99},
                    {"word": " open", "probability": 0.99},
                    {"word": " Calculator", "probability": 0.99},
                    {"word": " close", "probability": 0.99},
                    {"word": " Safari", "probability": 0.99},
                ],
            ))

        result = await self.client(handler).transcribe(_pcm(), sample_rate=16_000, language_hint="en")
        self.assertEqual(result.text, spoken)
        self.assertEqual(result.confidence, 0.99)
        self.assertIn("\n", result.text)

    async def test_token_probability_objects_are_evidence_and_ids_are_not(self) -> None:
        async def objects(request: httpx.Request) -> httpx.Response:
            return httpx.Response(200, json={
                "text": "Canopy, open Calculator",
                "language": "en",
                "segments": [{"text": "Canopy, open Calculator", "tokens": [
                    {"text": " Canopy", "p": 0.95},
                    {"text": " open Calculator", "p": 0.88},
                ]}],
            })

        async def ids(request: httpx.Request) -> httpx.Response:
            return httpx.Response(200, json={
                "text": "Canopy, open Calculator",
                "language": "english",
                "segments": [{"text": "Canopy, open Calculator", "tokens": [10, 11]}],
            })

        evidenced = await self.client(objects).transcribe(_pcm(), sample_rate=16_000, language_hint="en")
        plain = await self.client(ids).transcribe(_pcm(), sample_rate=16_000, language_hint="en")
        self.assertEqual(evidenced.confidence, 0.88)
        self.assertIsNone(plain.confidence)

    async def test_invalid_transcripts_and_redirects_are_discarded(self) -> None:
        cases = (
            httpx.Response(302, headers={"Location": "http://169.254.169.254/latest/meta-data"}),
            httpx.Response(301, headers={"Location": "http://127.0.0.1:9/v1/audio/transcriptions"}),
            httpx.Response(200, content=b"not-json"),
            httpx.Response(200, json={"text": 12}),
            httpx.Response(200, json={"text": "hello\x00", "language": "en"}),
            httpx.Response(200, json={"text": "hel\ufffdlo", "language": "en"}),
            httpx.Response(200, json={"text": "hola", "language": "spanish"}),
            httpx.Response(200, json={"text": "hello", "language": "english", "task": "translate"}),
            httpx.Response(200, json={"text": "hello", "language": "hindi"}),
            httpx.Response(200, json={"text": "hello", "language": "en", "duration": 45}),
            httpx.Response(500, json={"text": "hello", "language": "en"}),
        )
        for response in cases:
            self.requests.clear()

            async def handler(request: httpx.Request, response=response) -> httpx.Response:
                return response

            with self.subTest(status=response.status_code, body=response.content[:40]):
                with self.assertRaises(WhisperServerError) as caught:
                    await self.client(handler).transcribe(_pcm(), sample_rate=16_000, language_hint="en")
                message = str(caught.exception)
                self.assertNotIn("hello", message)
                self.assertNotIn("hola", message)
                self.assertNotIn("169.254.169.254", message)
                self.assertEqual(len(self.requests), 1)
                self.assertEqual(str(self.requests[0].url), ENDPOINT)

    async def test_no_speech_probability_does_not_become_a_command(self) -> None:
        async def handler(request: httpx.Request) -> httpx.Response:
            body = _verbose("Canopy, open Calculator", "english", 0.99)
            body["segments"][0]["no_speech_prob"] = 0.8
            return httpx.Response(200, json=body)

        result = await self.client(handler).transcribe(_pcm(), sample_rate=16_000, language_hint="en")
        self.assertEqual(result.text, "")
        self.assertIsNone(result.confidence)

    async def test_bounds_timeout_cancellation_and_stale_results(self) -> None:
        calls = {"n": 0}

        async def handler(request: httpx.Request) -> httpx.Response:
            calls["n"] += 1
            raise AssertionError("oversized audio must not be posted")

        client = self.client(handler)
        too_long = b"\x00\x01" * (int(30 * 16_000) + 1)
        with self.assertRaises(ValueError):
            await client.transcribe(too_long, sample_rate=16_000, language_hint="en")
        with self.assertRaises(ValueError):
            await client.transcribe(b"", sample_rate=16_000, language_hint="en")
        with self.assertRaises(WhisperServerError):
            await client.transcribe(_pcm(), sample_rate=16_000, language_hint="fr")
        self.assertEqual(calls["n"], 0)

        async def slow(request: httpx.Request) -> httpx.Response:
            await asyncio.sleep(0.3)
            return httpx.Response(200, json={"text": "late", "language": "en"})

        with self.assertRaises(WhisperServerError) as timed:
            await self.client(slow, timeout=0.05).transcribe(_pcm(), sample_rate=16_000, language_hint="en")
        self.assertIn("timed out", str(timed.exception))

        started = asyncio.Event()

        async def blocked(request: httpx.Request) -> httpx.Response:
            started.set()
            await asyncio.sleep(2)
            return httpx.Response(200, json={"text": "should-not-return", "language": "en"})

        task = asyncio.create_task(
            self.client(blocked).transcribe(_pcm(), sample_rate=16_000, language_hint="en"),
        )
        await asyncio.wait_for(started.wait(), 1)
        task.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await task

        release = asyncio.Event()
        entered = asyncio.Event()
        order = {"n": 0}

        async def overlap(request: httpx.Request) -> httpx.Response:
            order["n"] += 1
            if order["n"] == 1:
                entered.set()
                await release.wait()
                return httpx.Response(200, json={"text": "Open Calculator", "language": "english"})
            return httpx.Response(200, json=_verbose("कैनोपी, कैलकुलेटर खोलो", "hindi", 0.96))

        shared = self.client(overlap)
        pcm = _pcm()
        first = asyncio.create_task(shared.transcribe(pcm, sample_rate=16_000, language_hint="en"))
        await asyncio.wait_for(entered.wait(), 1)
        second = asyncio.create_task(shared.transcribe(pcm, sample_rate=16_000, language_hint="hi"))
        current = await asyncio.wait_for(second, 1)
        self.assertEqual(current.text, "कैनोपी, कैलकुलेटर खोलो")
        self.assertEqual(current.confidence, 0.96)
        release.set()
        with self.assertRaises(StaleWhisperResult):
            await asyncio.wait_for(first, 1)

    async def test_client_disables_proxy_environment_and_redirects(self) -> None:
        seen: dict = {}

        class RecordingClient(httpx.AsyncClient):
            def __init__(self, **kwargs):
                seen.update(kwargs)
                super().__init__(**kwargs)

        async def handler(request: httpx.Request) -> httpx.Response:
            return httpx.Response(200, json={"text": "hello", "language": "en"})

        with patch.dict(os.environ, {"HTTP_PROXY": "http://127.0.0.1:9", "HTTPS_PROXY": "http://127.0.0.1:9"}, clear=False):
            with patch("canopy_brain.audio.whisper_server.httpx.AsyncClient", RecordingClient):
                result = await self.client(handler).transcribe(_pcm(), sample_rate=16_000, language_hint="en")
        self.assertEqual(result.text, "hello")
        self.assertIsNone(result.confidence)
        self.assertFalse(seen["trust_env"])
        self.assertFalse(seen["follow_redirects"])

    async def test_oversized_response_stops_while_streaming(self) -> None:
        produced = {"n": 0}

        class Endless(httpx.AsyncByteStream):
            async def __aiter__(self):
                block = b"x" * 4096
                while True:
                    produced["n"] += len(block)
                    yield block

            async def aclose(self) -> None:
                return None

        class EndlessTransport(httpx.AsyncBaseTransport):
            async def handle_async_request(self, request: httpx.Request) -> httpx.Response:
                return httpx.Response(200, stream=Endless())

        client = WhisperCppServerSTT(URL, transport=EndlessTransport(), timeout=2)
        with self.assertRaises(WhisperServerError) as caught:
            await client.transcribe(_pcm(), sample_rate=16_000, language_hint="en")
        self.assertIn("exceeds limit", str(caught.exception))
        self.assertLessEqual(produced["n"], _MAX_RESPONSE_BYTES + 4096)
        self.assertGreater(produced["n"], _MAX_RESPONSE_BYTES)


class PipelineTests(unittest.IsolatedAsyncioTestCase):
    async def _run(
        self, payload: dict, *, language_hint: str = "hi",
    ) -> tuple[asyncio.Queue, asyncio.Queue, LiveSession]:
        requests: list[str] = []

        async def handler(request: httpx.Request) -> httpx.Response:
            requests.append(str(request.url))
            return httpx.Response(200, json=payload)

        live = LiveSession()
        commands: asyncio.Queue = asyncio.Queue()
        errors: asyncio.Queue = asyncio.Queue()
        voice = VoiceInput(
            live,
            stt=WhisperCppServerSTT(URL, transport=httpx.MockTransport(handler), timeout=2),
            on_command=commands.put,
            on_error=errors.put,
            on_interrupt=_noop,
        )
        self.addAsyncCleanup(voice.stop)
        live.start()
        self.assertTrue(voice.start(language_hint))
        self.assertEqual(voice.provider, "whisper.cpp-server")
        voice.feed(1, SENTENCE)
        for _ in range(100):
            if requests and (
                not commands.empty() or not errors.empty() or live.state == LiveState.STOPPED
            ):
                break
            await asyncio.sleep(0.01)
        self.assertEqual(requests, [ENDPOINT])
        return commands, errors, live

    async def test_missing_evidence_stays_a_written_response(self) -> None:
        commands, errors, live = await self._run({
            "text": "कैनोपी, कैलकुलेटर खोलो",
            "language": "hindi",
            "segments": [{"text": "कैनोपी, कैलकुलेटर खोलो", "tokens": [1, 2], "avg_logprob": -0.1}],
        })
        self.assertTrue(commands.empty())
        self.assertEqual(await asyncio.wait_for(errors.get(), 1), "कृपया अपना अनुरोध लिखकर पुष्टि करें।")
        self.assertNotEqual(live.state, LiveState.STOPPED)

    async def test_real_word_probabilities_can_reach_the_normal_command_path(self) -> None:
        commands, errors, _live = await self._run(
            _verbose("कैनोपी, कैलकुलेटर खोलो", "hindi", 0.98),
        )
        self.assertEqual(await asyncio.wait_for(commands.get(), 1), "कैलकुलेटर खोलो")
        self.assertTrue(errors.empty())

    async def test_partial_high_scores_stay_written(self) -> None:
        commands, errors, _live = await self._run(_verbose(
            "कैनोपी, कैलकुलेटर खोलो",
            "hindi",
            0.99,
            words=[
                {"word": " कैनोपी", "probability": 0.99},
                {"word": " कैलकुलेटर", "probability": 0.99},
            ],
        ))
        self.assertTrue(commands.empty())
        self.assertEqual(await asyncio.wait_for(errors.get(), 1), "कृपया अपना अनुरोध लिखकर पुष्टि करें।")

    async def test_different_hindi_verb_is_not_evidence_for_open(self) -> None:
        commands, errors, _live = await self._run(_verbose(
            "कैनोपी, कैलकुलेटर खोलो",
            "hindi",
            0.99,
            words=[
                {"word": " कैनोपी", "probability": 0.99},
                {"word": " कैलकुलेटर", "probability": 0.99},
                {"word": " खेलो", "probability": 0.99},
            ],
        ))
        self.assertTrue(commands.empty())
        self.assertEqual(await asyncio.wait_for(errors.get(), 1), "कृपया अपना अनुरोध लिखकर पुष्टि करें।")

    async def test_newline_compound_command_stays_written(self) -> None:
        commands, errors, _live = await self._run(_verbose(
            "Canopy, open Calculator\nclose Safari",
            "english",
            0.99,
            words=[
                {"word": " Canopy", "probability": 0.99},
                {"word": " open", "probability": 0.99},
                {"word": " Calculator", "probability": 0.99},
                {"word": " close", "probability": 0.99},
                {"word": " Safari", "probability": 0.99},
            ],
        ), language_hint="en")
        self.assertTrue(commands.empty())
        self.assertEqual(
            await asyncio.wait_for(errors.get(), 1),
            "Give one spoken command at a time, or type the full request.",
        )

    async def test_low_probability_does_not_dispatch(self) -> None:
        commands, errors, _live = await self._run(
            _verbose("कैनोपी, कैलकुलेटर खोलो", "hindi", 0.2),
        )
        self.assertTrue(commands.empty())
        self.assertEqual(await asyncio.wait_for(errors.get(), 1), "कृपया अपना अनुरोध लिखकर पुष्टि करें।")

    async def test_stop_still_interrupts_without_a_confidence_score(self) -> None:
        commands, errors, live = await self._run({"text": "रुको", "language": "hindi"})
        self.assertEqual(live.state, LiveState.STOPPED)
        self.assertTrue(commands.empty())
        self.assertTrue(errors.empty())


async def _noop() -> None:
    return None
