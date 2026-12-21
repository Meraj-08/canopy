"""Run with python3.11 -m unittest discover -s scripts -p test_local_asr.py."""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch
import wave

import local_asr as asr

FIXTURE = Path(__file__).parent / "fixtures" / "whisper-self-test.wav"
CLI = Path(asr.__file__)
ID = "qwen3-asr-0.6b-mlx-4bit"


class CatalogTests(unittest.TestCase):
    def test_catalog(self):
        self.assertEqual(set(asr.MODELS), {
            "parakeet-tdt-0.6b-v3-mlx", "phonon-2.5-english", "phonon-2.5-multilingual",
            ID, "qwen3-asr-1.7b-mlx-4bit",
        })
        self.assertEqual(sum(len(m["files"]) for m in asr.MODELS.values()), 31)
        for key, model in asr.MODELS.items():
            self.assertRegex(model["revision"], r"^[a-f0-9]{40}$")
            self.assertRegex(model["repo"], r"^(mlx-community|FermionResearch)/[\w.-]+$")
            self.assertIn("config.json", model["files"])
            for name, pin in model["files"].items():
                self.assertRegex(name, r"^[\w.-]+\.(json|txt|safetensors|model|vocab|fsq)$")
                self.assertGreater(pin["bytes"], 0)
                self.assertRegex(pin["sha256"], r"^[a-f0-9]{64}$")
            if key.startswith("qwen"):
                self.assertTrue({"model.safetensors", "vocab.json", "merges.txt",
                                 "tokenizer_config.json"} <= model["files"].keys())

    def test_cli_list_and_unknown_id_without_packages(self):
        command = [sys.executable, "-IS", str(CLI)]
        listing = json.loads(subprocess.check_output(command + ["list"]))
        self.assertEqual(len(listing["models"]), 5)
        bad = subprocess.run(command + ["download", "--model", "../bad", "--cache", "unused"],
                             capture_output=True)
        self.assertEqual(bad.returncode, 2)

    def test_redirect_restrictions(self):
        asr.check_host("https://cas-bridge.xethub.hf.co/example")
        for url in ("http://huggingface.co/x", "https://hf.co.example.com/x", "file:///tmp/x",
                    "https://user@huggingface.co/x", "https://huggingface.co:9999"):
            with self.subTest(url=url), self.assertRaises(asr.Refusal):
                asr.check_host(url)

    def test_no_python_network_during_local_inference(self):
        for event in ("socket.connect", "socket.getaddrinfo", "socket.sendto", "socket.sendmsg"):
            with self.assertRaises(asr.Refusal):
                asr.deny_network(event, ())


class CacheTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.cache = Path(temp.name)
        self.directory = self.cache / ID / asr.MODELS[ID]["revision"]
        self.path = self.directory / "config.json"
        self.partial = self.directory.parent / f".{self.directory.name}.config.json.part"
        pin = {"bytes": 3, "sha256": hashlib.sha256(b"abc").hexdigest()}
        patcher = patch.dict(asr.MODELS[ID], files={"config.json": pin})
        patcher.start()
        self.addCleanup(patcher.stop)
        self.opener = self.enterContext(patch("urllib.request.build_opener")).return_value
        self.opener.open.return_value = io.BytesIO(b"abc")

    def test_download_once_and_verify_offline(self):
        self.assertEqual(asr.prepare(self.cache, ID, download=True), self.directory.resolve())
        self.assertEqual(self.path.read_bytes(), b"abc")
        asr.prepare(self.cache, ID, download=True)
        asr.prepare(self.cache, ID)
        self.opener.open.assert_called_once()
        self.assertEqual(self.opener.open.call_args.args[0].full_url,
                         "https://huggingface.co/mlx-community/Qwen3-ASR-0.6B-4bit/resolve/"
                         "313d850181767edf09f00a9c289becca70e58cd0/config.json")

    def test_resume_after_interruption_checks_full_file(self):
        self.opener.open.return_value = io.BytesIO(b"a")
        with self.assertRaisesRegex(asr.Refusal, "Incomplete"):
            asr.prepare(self.cache, ID, download=True)
        self.assertFalse(self.path.exists())
        self.assertEqual(self.partial.read_bytes(), b"a")
        response = io.BytesIO(b"bc")
        response.status = 206
        response.headers = {"Content-Range": "bytes 1-2/3"}
        self.opener.open.return_value = response
        asr.prepare(self.cache, ID, download=True)
        self.assertEqual(self.opener.open.call_args.args[0].get_header("Range"), "bytes=1-")
        self.assertEqual(self.path.read_bytes(), b"abc")
        self.assertFalse(self.partial.exists())

    def test_wrong_range_never_appended(self):
        self.directory.mkdir(parents=True)
        self.partial.write_bytes(b"a")
        for status, header in ((200, ""), (206, "bytes 0-2/3"), (206, "bytes 1-2/4")):
            response = io.BytesIO(b"bc")
            response.status = status
            response.headers = {"Content-Range": header}
            self.opener.open.return_value = response
            with self.assertRaisesRegex(asr.Refusal, "range"):
                asr.prepare(self.cache, ID, download=True)
            self.assertEqual(self.partial.read_bytes(), b"a")
            self.assertFalse(self.path.exists())

    def test_bad_resume_prefix_fails_final_hash(self):
        self.directory.mkdir(parents=True)
        self.partial.write_bytes(b"x")
        response = io.BytesIO(b"bc")
        response.status = 206
        response.headers = {"Content-Range": "bytes 1-2/3"}
        self.opener.open.return_value = response
        with self.assertRaisesRegex(asr.Refusal, "SHA-256"):
            asr.prepare(self.cache, ID, download=True)
        self.assertFalse(self.partial.exists())
        self.assertFalse(self.path.exists())

    def test_resume_does_not_follow_links(self):
        self.directory.mkdir(parents=True)
        target = self.cache / "target"
        target.write_bytes(b"a")
        self.partial.symlink_to(target)
        with self.assertRaises(OSError):
            asr.prepare(self.cache, ID, download=True)
        self.partial.unlink()
        os.link(target, self.partial)
        with self.assertRaises(asr.Refusal):
            asr.prepare(self.cache, ID, download=True)
        self.assertEqual(target.read_bytes(), b"a")
        self.opener.open.assert_not_called()

    def test_bad_download_never_published(self):
        for payload in (b"abcd", b"xyz"):
            self.opener.open.return_value = io.BytesIO(payload)
            with self.subTest(payload=payload), self.assertRaises(asr.Refusal):
                asr.prepare(self.cache, ID, download=True)
            self.assertFalse(self.path.exists())
            self.assertEqual(list(self.directory.parent.iterdir()), [self.directory])

    def test_missing_cache_never_downloaded(self):
        with self.assertRaises(asr.Refusal):
            asr.prepare(self.cache, ID)
        self.opener.open.assert_not_called()
        self.assertFalse(self.directory.exists())

    def test_existing_corrupt_data_not_replaced(self):
        self.directory.mkdir(parents=True)
        self.path.write_bytes(b"xyz")
        with self.assertRaisesRegex(asr.Refusal, "SHA-256"):
            asr.prepare(self.cache, ID, download=True)
        self.assertEqual(self.path.read_bytes(), b"xyz")
        self.opener.open.assert_not_called()

    def test_extra_safetensors_blocked(self):
        asr.prepare(self.cache, ID, download=True)
        (self.directory / "rogue.safetensors").touch()
        with self.assertRaisesRegex(asr.Refusal, "Unexpected"):
            asr.prepare(self.cache, ID)

    def test_symlinked_directory_or_file_blocked(self):
        self.directory.mkdir(parents=True)
        target = self.cache / "target"
        target.write_bytes(b"abc")
        self.path.symlink_to(target)
        with self.assertRaises(asr.Refusal):
            asr.prepare(self.cache, ID)
        self.directory.rename(self.directory.parent / "real")
        self.directory.symlink_to(self.directory.parent / "real")
        with self.assertRaises(asr.Refusal):
            asr.prepare(self.cache, ID, download=True)
        self.opener.open.assert_not_called()

    def test_download_checks_runtime_first(self):
        args = argparse.Namespace(command="download", model=ID, cache=self.cache)
        with patch.dict(os.environ), patch("platform.machine", return_value="x86_64"):
            with self.assertRaisesRegex(asr.Refusal, "Apple silicon"):
                asr.run(args)
        self.opener.open.assert_not_called()

    def test_transcribe_checks_hash_before_runtime(self):
        self.directory.mkdir(parents=True)
        self.path.write_bytes(b"xyz")
        args = argparse.Namespace(command="transcribe", model=ID, cache=self.cache, audio=FIXTURE)
        with patch.dict(os.environ), patch("sys.addaudithook") as hook, patch.object(asr, "preflight") as runtime:
            with self.assertRaisesRegex(asr.Refusal, "SHA-256"):
                asr.run(args)
        hook.assert_called_once_with(asr.deny_network)
        runtime.assert_not_called()
        self.opener.open.assert_not_called()

    def test_transcribe_receives_only_verified_local_files_and_pcm(self):
        asr.prepare(self.cache, ID, download=True)
        args = argparse.Namespace(command="transcribe", model=ID, cache=self.cache, audio=FIXTURE)
        with patch.dict(os.environ), patch("sys.addaudithook"), patch.object(asr, "preflight"), \
                patch.object(asr, "transcribe", return_value="example") as decode:
            result = asr.run(args)
            self.assertEqual(os.environ["HF_HUB_OFFLINE"], "1")
            self.assertEqual(os.environ["FERMION_DEVICE"], "mlx")
        decode.assert_called_once_with("qwen3", self.directory.resolve(), asr.read_pcm(FIXTURE))
        self.assertTrue(result["verified"])
        self.assertEqual(result["text"], "example")
        self.opener.open.assert_called_once()


class AudioTests(unittest.TestCase):
    def test_qwen_receives_english_and_local_directory(self):
        numpy, engine = Mock(), Mock()
        numpy.frombuffer.return_value.astype.return_value = 32768
        engine.transcribe.return_value.text = " example "
        with patch.dict(sys.modules, numpy=numpy, mlx_qwen3_asr=engine):
            result = asr.transcribe("qwen3", Path("/model"), b"pcm")
            self.assertEqual(result, "example")
            engine.transcribe.assert_called_once_with(1.0, model="/model", language="English")
            engine.transcribe.return_value.text = " "
            with self.assertRaisesRegex(asr.Refusal, "No speech"):
                asr.transcribe("qwen3", Path("/model"), b"pcm")

    def test_parakeet_uses_in_memory_mel_features(self):
        numpy, mlx, engine, audio = Mock(), Mock(), Mock(), Mock()
        numpy.frombuffer.return_value.astype.return_value = 0
        model = engine.from_pretrained.return_value
        model.generate.return_value = [Mock(text="example")]
        modules = {"numpy": numpy, "mlx": mlx, "mlx.core": mlx.core,
                   "parakeet_mlx": engine, "parakeet_mlx.audio": audio}
        with patch.dict(sys.modules, modules):
            self.assertEqual(asr.transcribe("parakeet", Path("/local"), b"pcm"), "example")
        engine.from_pretrained.assert_called_once_with("/local")
        audio.get_logmel.assert_called_once_with(mlx.core.array.return_value, model.preprocessor_config)
        model.generate.assert_called_once_with(audio.get_logmel.return_value)

    def test_bundled_synthetic_fixture(self):
        self.assertEqual(hashlib.sha256(FIXTURE.read_bytes()).hexdigest(),
                         "3e1cf3f3a819a80feeed7833b21a121a04a08593bd22f5f5a119041dce4432e5")
        self.assertGreater(len(asr.read_pcm(FIXTURE)), 3200)

    def test_refuse_wrong_format_duration_or_truncated_pcm(self):
        with tempfile.TemporaryDirectory() as temp:
            wav = Path(temp) / "test.wav"
            for channels, width, rate, frames in (
                (2, 2, 16000, 1600), (1, 1, 16000, 1600), (1, 2, 8000, 1600),
                (1, 2, 16000, 0), (1, 2, 16000, 480001),
            ):
                with wave.open(str(wav), "wb") as out:
                    out.setparams((channels, width, rate, frames, "NONE", "PCM"))
                    out.writeframes(bytes(channels * width * frames))
                with self.assertRaises(asr.Refusal):
                    asr.read_pcm(wav)
            wav.write_bytes(FIXTURE.read_bytes()[:2048])
            with self.assertRaises(asr.Refusal):
                asr.read_pcm(wav)


@unittest.skipUnless(os.getenv("CANOPY_LOCAL_ASR_FIXTURE_MODELS"), "optional local MLX fixture")
class LocalFixtureTests(unittest.TestCase):
    def test_explicitly_cached_models(self):
        for model in os.environ["CANOPY_LOCAL_ASR_FIXTURE_MODELS"].split(","):
            with self.subTest(model=model):
                result = json.loads(subprocess.check_output([
                    sys.executable, "-I", "-B", str(CLI), "transcribe", "--model", model,
                    "--cache", os.environ["CANOPY_LOCAL_ASR_FIXTURE_CACHE"], "--audio", str(FIXTURE)
                ], timeout=180))
                self.assertEqual(result["model"], model)
                self.assertTrue(result["verified"])
                self.assertEqual(re.findall("[a-z]+", result["text"].lower()),
                                 "the quick brown fox jumps over the lazy dog".split())


if __name__ == "__main__":
    unittest.main()
