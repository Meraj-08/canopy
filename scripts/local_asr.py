#!/usr/bin/env python3
"""Opt-in local English WAV transcription. See docs/local-asr.md."""
import argparse
import contextlib
import fcntl
import hashlib
import importlib.metadata
import json
import os
from pathlib import Path
import platform
import stat
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
import wave

MODELS = json.loads(Path(__file__).with_name("local_asr_models.json").read_text())
RUNTIMES = {
    "phonon": ("fermion-research", "0.2.22"),
    "parakeet": ("parakeet-mlx", "0.8.2"),
    "qwen3": ("mlx-qwen3-asr", "0.4.4"),
}


class Refusal(Exception):
    """A diagnostic safe to print without exposing audio, paths or signed URLs."""


def check_file(path, pin):
    if path.is_symlink() or not path.is_file() or path.stat().st_size != pin["bytes"]:
        raise Refusal(f"Missing, unsafe or wrong size: {path.name}")
    with path.open("rb") as source:
        if hashlib.file_digest(source, "sha256").hexdigest() != pin["sha256"]:
            raise Refusal(f"SHA-256 mismatch: {path.name}")


def check_host(url):
    parsed = urllib.parse.urlsplit(url)
    host = parsed.hostname or ""
    if (parsed.scheme != "https" or parsed.username is not None or parsed.port not in (None, 443)
            or not (host == "huggingface.co" or host.endswith((".huggingface.co", ".hf.co")))):
        raise Refusal("Unexpected model download host")


class ModelRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        check_host(newurl)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def download_file(model, path, pin):
    url = f"https://huggingface.co/{model['repo']}/resolve/{model['revision']}/{path.name}"
    check_host(url)
    opener = urllib.request.build_opener(ModelRedirect)
    # Keep partial transfers outside the revision directory, scoped to one immutable pin.
    partial = path.parent.parent / f".{model['revision']}.{path.name}.part"
    flags = os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK
    with os.fdopen(os.open(partial, flags, 0o600), "r+b") as dest:
        info = os.fstat(dest.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise Refusal("Unsafe partial download")
        fcntl.flock(dest, fcntl.LOCK_EX | fcntl.LOCK_NB)
        offset = dest.seek(0, os.SEEK_END)
        size = pin["bytes"]
        if offset > size:
            raise Refusal(f"Oversized partial download: {path.name}")
        if offset < size:
            request = urllib.request.Request(url)
            if offset:
                request.add_header("Range", f"bytes={offset}-")
            with opener.open(request, timeout=60) as source:
                if offset and (source.status != 206 or source.headers.get("Content-Range")
                               != f"bytes {offset}-{size - 1}/{size}"):
                    raise Refusal("Server did not honor the requested resume range")
                remaining = size - offset
                while block := source.read(min(1024 * 1024, remaining + 1)):
                    remaining -= len(block)
                    if remaining < 0:
                        partial.unlink()
                        raise Refusal(f"Oversized download: {path.name}")
                    dest.write(block)
                if remaining:
                    raise Refusal("Incomplete transfer. Run download again to resume.")
            dest.flush()
        try:
            check_file(partial, pin)
        except Refusal:
            partial.unlink()
            raise
        os.link(partial, path)  # Atomic publication without replacing an existing entry.
        partial.unlink()


def prepare(cache, model_id, *, download=False):
    model = MODELS[model_id]
    directory = cache / model_id / model["revision"]
    for folder in (cache, directory.parent, directory):
        if folder.is_symlink():
            raise Refusal("Symlink in model cache")
        if download:
            folder.mkdir(mode=0o700, parents=True, exist_ok=True)
        if not folder.is_dir():
            raise Refusal("Model missing. Run download explicitly.")
    files = model["files"]
    if {p.name for p in directory.iterdir()} - files.keys():
        raise Refusal("Unexpected files in model directory")
    for name, pin in sorted(files.items(), key=lambda pair: pair[1]["bytes"]):
        path = directory / name
        if download and not path.is_symlink() and not path.exists():
            download_file(model, path, pin)
        else:
            check_file(path, pin)
    return directory.resolve()


def read_pcm(path):
    if path.is_symlink() or not path.is_file() or path.stat().st_size > 1_100_000:
        raise Refusal("Expected a short, regular WAV file")
    with wave.open(str(path), "rb") as wav:
        frames = wav.getnframes()
        if (wav.getnchannels(), wav.getsampwidth(), wav.getframerate()) != (1, 2, 16000) or not (
            1600 <= frames <= 30 * 16000
        ):
            raise Refusal("Expected 0.1–30 seconds of mono 16 kHz PCM16 WAV")
        pcm = wav.readframes(frames)
        if len(pcm) != 2 * frames:
            raise Refusal("Incomplete WAV")
        return pcm


def deny_network(event, args):
    if event in {"socket.connect", "socket.getaddrinfo", "socket.sendto", "socket.sendmsg"}:
        raise Refusal("Network access disabled during local inference")


def preflight(family):
    if (sys.platform, platform.machine()) != ("darwin", "arm64"):
        raise Refusal("Requires native Apple silicon Python")
    packages = [("mlx", "0.33.0"), ("mlx-metal", "0.33.0"), RUNTIMES[family]]
    if family == "phonon":
        packages.append(("mlx-audio", "0.6.12"))
    for package, version in packages:
        if importlib.metadata.version(package) != version:
            raise Refusal(f"Requires {package}=={version}")
    import mlx.core as mx

    if not mx.metal.is_available():
        raise Refusal("Metal unavailable")
    if family == "phonon":
        from fermion._speech import _fsq, gate
        from mlx_audio.stt.models.parakeet import Model  # noqa: F401

        if not gate.available() or not _fsq.available()[0]:
            raise Refusal("Phonon MLX runtime or FSQ decoder unavailable")
    elif family == "parakeet":
        import parakeet_mlx  # noqa: F401
    else:
        import mlx_qwen3_asr  # noqa: F401


def phonon(directory, samples):
    import fermion
    from fermion._speech import _fsq

    profile = json.loads((directory / "config.json").read_text())["artifact_fsq"]
    archive, = directory.glob("*.fsq")
    pin = MODELS[directory.parent.name]["files"][archive.name]
    if (archive.name != profile["filename"] or pin["sha256"] != profile["sha256"]
            or pin["bytes"] != profile["download_bytes"]):
        raise Refusal("Phonon archive mismatch")
    with tempfile.TemporaryDirectory() as scratch:
        # Fermion selects the language profile and lead padding from this folder name.
        unpacked = Path(scratch) / profile["unpack_dir"]
        _fsq.unpack(archive, unpacked, threads=1)
        # FSQ verifies the internal network config. The public config describes the archive.
        published = (directory / "packed_manifest.json").read_bytes()
        if (unpacked / "packed_manifest.json").read_bytes() != published:
            raise Refusal("Phonon metadata mismatch")
        manifest = json.loads(published)
        check_file(unpacked / "model.fermion", {
            "bytes": manifest["container_bytes"], "sha256": manifest["container_sha256"]
        })
        return fermion.load_speech(str(unpacked)).transcribe_array(samples)[0]


def transcribe(family, directory, pcm):
    import numpy as np

    samples = np.frombuffer(pcm, dtype="<i2").astype(np.float32) / 32768.0
    if family == "phonon":
        text = phonon(directory, samples)
    elif family == "qwen3":
        import mlx_qwen3_asr

        text = mlx_qwen3_asr.transcribe(samples, model=str(directory), language="English").text
    elif family == "parakeet":
        import mlx.core as mx
        import parakeet_mlx
        from parakeet_mlx.audio import get_logmel

        model = parakeet_mlx.from_pretrained(str(directory))
        mel = get_logmel(mx.array(samples), model.preprocessor_config)
        text = model.generate(mel)[0].text
    else:
        raise Refusal("Unsupported runtime")
    if not isinstance(text, str) or not text.strip():
        raise Refusal("No speech recognized")
    return text.strip()


def run(args):
    if args.command == "list":
        return {"models": [
            {"id": key, "revision": spec["revision"], "license": spec["license"],
             "bytes": sum(p["bytes"] for p in spec["files"].values())}
            for key, spec in MODELS.items()
        ]}
    family = args.model.split("-")[0]
    result = {"model": args.model, "revision": MODELS[args.model]["revision"]}
    if args.command == "transcribe":
        sys.addaudithook(deny_network)
        pcm = read_pcm(args.audio)
    # Use Fermion's standard MLX decoder. Its optional tdt16 fast path fails with
    # mismatched array shapes on the bundled fixture with the pinned MLX version.
    os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1",
                      HF_HUB_DISABLE_IMPLICIT_TOKEN="1", FERMION_DEVICE="mlx", FERMION_P2_FAST="")
    if args.command == "download":
        preflight(family)
    directory = prepare(args.cache, args.model, download=args.command == "download")
    result["verified"] = True
    if args.command == "transcribe":
        preflight(family)
        result["text"] = transcribe(family, directory, pcm)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("list")
    for name in ("download", "verify", "transcribe"):
        command = commands.add_parser(name)
        command.add_argument("--cache", type=Path, required=True)
        command.add_argument("--model", choices=MODELS, required=True)
        if name == "transcribe":
            command.add_argument("--audio", type=Path, required=True)
    args = parser.parse_args()
    try:
        with contextlib.redirect_stdout(sys.stderr):
            result = run(args)
    except Refusal as exc:
        result = {"error": str(exc)}
    except urllib.error.HTTPError as exc:
        result = {"error": f"Download failed (HTTP {exc.code})"}
    except ImportError:
        result = {"error": "Missing runtime. Install the locked local ASR wheels."}
    except (Exception, SystemExit) as exc:
        result = {"error": f"{args.command} failed ({type(exc).__name__})"}
    print(json.dumps(result))
    return int("error" in result)


if __name__ == "__main__":
    sys.exit(main())
