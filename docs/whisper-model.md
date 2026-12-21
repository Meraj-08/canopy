# Manage the local Whisper base model

Use this Python tool on macOS or Linux to keep a verified copy of the multilingual
whisper.cpp base model for Canopy's local transcription adapter. It works offline
with a file you already have. It never downloads weights, installs or runs
executables, enables the microphone, or changes your settings.

## Import a local file

Use a Python environment with Canopy Brain's dependencies available. From the
repository root, point Python at the source tree if the package isn't installed.

```sh
export PYTHONPATH="$PWD/brain/src"
python3 -m canopy_brain.whisper_model install "/path/to/ggml-base.bin"
python3 -m canopy_brain.whisper_model status
```

`import` is an alias for `install`. The source must be a regular file. The tool
copies it into a private staging file and checks the copy against the
[upstream Git LFS pointer](https://huggingface.co/ggerganov/whisper.cpp/blob/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-base.bin)
before publishing it. Only the multilingual `ggml-base.bin` matches both pins.

- Size in bytes is `147951465`.
- SHA-256 is `60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe`.

The managed file lives in `~/Library/Application Support/Canopy/SpeechModels`
on macOS or `~/.local/share/canopy/SpeechModels` on Linux. Install refuses to
overwrite an existing entry. Both `status` and `path` recheck the entire file.
A missing, unsafe or mismatched file gives a nonzero exit code and an error on
standard error. Only a successful `path` prints a model path.

## Launch with offline transcription

Use a trusted, already installed `whisper-cli`. Quit Canopy before starting it
again. On macOS, replace the example paths below with your existing executable
and app paths. The app passes these three environment variables to its managed
brain process. The subshell stops if model verification fails.

```sh
(
  model="$(python3 -m canopy_brain.whisper_model path)" || exit 1
  export CANOPY_STT=local
  export CANOPY_WHISPER_MODEL="$model"
  export CANOPY_WHISPER_BIN="/absolute/path/to/whisper-cli"
  "/Applications/Canopy.app/Contents/MacOS/Canopy"
)
```

For a helper-only Canopy bundle (V04, signed `Contents/MacOS/whisper-cli` without
bundled `ggml-base.bin`), `BrainProcessManager` discovers the helper via
`discoverBundledSpeech(in:)` and accepts a verified external model path via
`configureBundledSpeech(in:bundle:verifiedExternalModelPath:)` or
`start(plan:secrets:verifiedExternalModelPath:)`. Explicit `CANOPY_STT`,
`CANOPY_WHISPER_BIN`, and `CANOPY_WHISPER_MODEL` environment variables always
take precedence and are never silently overridden. Invalid external model paths
(missing, empty, relative, or symlink) are rejected without falling back to
unverified or bundled weights.

For a separately launched Python brain, use the same three variables in your
existing authenticated launch command. Restart with a fresh `path` check after
changing the file. The adapter reads the supplied path at runtime. It does not
recheck the digest itself. This configuration leaves bundled resources and
Setup's bundled-file indicators unchanged.

Microphone access and live input still require opt-in. This choice controls speech
recognition only. A cloud planner can still receive transcribed commands or
authorized screen context. Use local-only planning if you want both to stay local.

## Remove the managed copy

Stop the brain and remove the path override from future launches first.

```sh
python3 -m canopy_brain.whisper_model remove
```

Removal takes no path. It verifies and unlinks only Canopy's managed copy, leaving
the source file and neighboring files intact. If verification fails, inspect the
entry in the directory above and move it aside manually before importing a fresh
copy. The tool refuses to remove an unknown file or follow a link.
