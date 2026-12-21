# Local English WAV transcription

`scripts/local_asr.py` is a standalone, opt-in experiment for Apple silicon. It reads a short file and prints JSON to stdout. It has no microphone or command execution path and does not modify Canopy, the native model picker, managed Whisper files, settings, or routing. A synthetic fixture match does not qualify a model for production, human English accuracy, Hindi or Hinglish.

## Set up a private environment

Use native arm64 CPython 3.11 on macOS 15 or later with Metal. Run these commands from the repository root. The temporary directory keeps the virtual environment, download cache and model cache separate from the app. Keep the shell open for the commands below.

```sh
work="$(mktemp -d)"
export UV_CACHE_DIR="$work/uv" HF_HOME="$work/hf"
uv venv --python python3.11 "$work/venv"
py="$work/venv/bin/python"
uv pip install --python "$py" --no-deps --require-hashes --only-binary :all: \
  -r scripts/local_asr_requirements.txt
cache="$work/models"
"$py" -I -B scripts/local_asr.py list
```

The wheel lock includes the MLX file inference dependencies. Keep `--no-deps` because Fermion's general package metadata also requests PyTorch for other backends. No model repository Python files, custom transformers code, source builds or global installs are needed.

## Download one model and test locally

Pick one ID from the table. Only `download` requests model files over HTTPS. This step contacts Hugging Face for public artifacts and never accepts audio. Allow disk space for the listed files and working memory for the model. Phonon also unpacks about 178 MB temporarily for each transcription.

| ID | Download | Weight license | Library |
| --- | ---: | --- | --- |
| [phonon-2.5-english](https://huggingface.co/FermionResearch/Phonon-2.5-English) | 158 MB | CC BY 4.0 | [fermion-research](https://pypi.org/project/fermion-research/0.2.22/) |
| [phonon-2.5-multilingual](https://huggingface.co/FermionResearch/Phonon-2.5) | 156 MB | CC BY 4.0 | fermion-research |
| [qwen3-asr-0.6b-mlx-4bit](https://huggingface.co/mlx-community/Qwen3-ASR-0.6B-4bit) | 713 MB | Apache 2.0 | [mlx-qwen3-asr](https://pypi.org/project/mlx-qwen3-asr/0.4.4/) |
| [qwen3-asr-1.7b-mlx-4bit](https://huggingface.co/mlx-community/Qwen3-ASR-1.7B-4bit) | 1.61 GB | Apache 2.0 | mlx-qwen3-asr |
| [parakeet-tdt-0.6b-v3-mlx](https://huggingface.co/mlx-community/parakeet-tdt-0.6b-v3) | 2.51 GB | CC BY 4.0 | [parakeet-mlx](https://pypi.org/project/parakeet-mlx/0.8.2/) |

```sh
model=phonon-2.5-english
"$py" -I -B scripts/local_asr.py download --cache "$cache" --model "$model"
"$py" -I -B scripts/local_asr.py verify --cache "$cache" --model "$model"
"$py" -I -B scripts/local_asr.py transcribe --cache "$cache" --model "$model" \
  --audio scripts/fixtures/whisper-self-test.wav
```

The bundled Samantha fixture should produce “The quick brown fox jumps over the lazy dog.” Input is mono 16 kHz PCM16 WAV, 0.1 to 30 seconds. The transcript is printed in the `text` field. Treat stdout as sensitive if using other files. A nonzero exit indicates an error. The `verified` field records artifact integrity only.

- Use a private, trusted cache. `scripts/local_asr_models.json` mirrors the five Swift catalog revisions and all 31 file pins. Each model directory is `<cache>/<id>/<revision>/`. Files are staged separately and published individually after SHA-256 and byte-count checks.
- Repeat the same `download` command after an interruption. Verified files are reused, and `<cache>/<id>/.<revision>.<filename>.part` resumes only when the server returns the exact remaining range. The entire file is checked again before publication. If an existing cache entry is corrupt or a proxy ignores range requests, choose a fresh cache or remove the affected entry manually.
- Both `verify` and `transcribe` refuse missing, altered, symlinked or unexpected model files. Neither downloads anything. The inference process uses explicit local model paths, offline Hub flags, a Python socket audit hook and in-memory samples. These safeguards are not an OS network sandbox. No remote recognizer or fallback is configured.
- Phonon uses the pinned wheel's private FSQ decoder and public local-directory loader. Each run checks the unpacked manifest and container, then uses the standard MLX decoder because the optional fast path failed on this fixture. Qwen receives English as the requested language. Parakeet and multilingual Phonon infer language from audio.
- Keep model updates synchronized with `LocalASRCatalog.swift`. Recheck package hashes, the FSQ decoder, config, tokenizers and all fixture results before updating pins.

## Offline tests

The first command needs only Python 3.11. The second runs the same suite plus real inference on explicitly cached models. Set `CANOPY_LOCAL_ASR_FIXTURE_MODELS` to a comma-separated list for sequential checks. No tests initiate downloads.

```sh
python3.11 -B -m unittest discover -s scripts -p test_local_asr.py
CANOPY_LOCAL_ASR_FIXTURE_CACHE="$cache" CANOPY_LOCAL_ASR_FIXTURE_MODELS="$model" \
  "$py" -B -m unittest discover -s scripts -p test_local_asr.py
```
