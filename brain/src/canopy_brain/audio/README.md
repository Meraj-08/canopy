# Live microphone input

The desktop sends mono PCM16 at 24 kHz. Each authenticated live session
has its own speech detector, short pre-roll and utterance buffer. A new
speech onset interrupts pending work even before the words are recognized.
This can also happen if someone else speaks near the microphone. The brain
dispatches only final transcripts through the normal desktop action checks.

## Speech paths

| Path | Selection | Where audio goes | Confidence | If it fails |
| --- | --- | --- | --- | --- |
| whisper-cli | Default. `CANOPY_STT` unset or `local`, plus a model file and `whisper-cli` | Nowhere. The model runs in a local subprocess | Minimum token probability from the CLI JSON, or none when those probabilities are absent | Voice stays off or reports a written failure. It does not switch to the network |
| whisper.cpp server | Explicit `CANOPY_STT=whisper-server` and a loopback URL | Only `http://127.0.0.1` or `http://[::1]` with an explicit port | Minimum per-word probability when the server sends one for every spoken word. Token ids, average log probability, and language-detection probability are not confidence | Written failure. No cloud request and no silent switch to whisper-cli |
| OpenAI | Explicit `CANOPY_STT=openai` and a key, and not local-only mode | `https://api.openai.com` before the wake-word check | Token log probabilities only when the response includes them | A local-only session refuses this path |
| Tests | Injected adapter | Nowhere | Whatever the fixture returns | Not used in production |

Answers stay written. A transcript without usable recognition evidence asks for written confirmation instead of running a desktop action. “Stop”, “रुको”, and “ruko” still interrupt. The server path does not reserve a cloud budget and does not send an API key.

## Configure transcription

Choose one backend in the environment of the brain process. The automatically
launched brain inherits the environment of the macOS app. Restart the brain
after changing the configuration.

For offline transcription, install whisper.cpp and a multilingual model.
Set these paths to your local files before starting Canopy. The CLI remains
the default, including its optional Hindi grammar file.

```sh
export CANOPY_STT=local
export CANOPY_WHISPER_BIN=/absolute/path/to/whisper-cli
export CANOPY_WHISPER_MODEL=/absolute/path/to/multilingual-model.bin
```

The executable can also be found through PATH. The local adapter converts the
audio to 16 kHz mono, creates a temporary WAV for whisper-cli and removes it
when the process finishes or is cancelled. Local transcription only governs
speech recognition. A configured cloud planner may still receive commands
or screen context.

To use a whisper.cpp server that is already running on this machine, opt in
explicitly. Canopy does not download a model or start the server. Bind the
server to a literal loopback address and the transcription path, with a
multilingual model when Hindi is needed:

```sh
export CANOPY_STT=whisper-server
export CANOPY_WHISPER_SERVER_URL=http://127.0.0.1:8178/v1
```

`CANOPY_WHISPER_SERVER_URL` may also be `http://[::1]:PORT/v1` or the full
`/v1/audio/transcriptions` path. A bare origin such as `http://127.0.0.1:8178`
is refused. Other hosts, `localhost`, missing ports,
HTTPS, userinfo, queries, fragments, proxies, and redirects are refused.
The client ignores `HTTP_PROXY` and related variables for this call.

Leave the server language on automatic detection. Canopy sends `en` or `hi`
only when the live session selects that language, and it rejects a transcript
the server labels as anything else. Without per-word probabilities, Canopy
keeps the text for a written reply and does not invent a confidence score.

To explicitly use cloud transcription, set `CANOPY_STT=openai` and configure
`OPENAI_API_KEY` in the app's secret store or the brain process environment.
This sends detected speech to OpenAI **before** checking for a wake word,
including any nearby conversations captured while listening. A key by itself
does not enable this mode.

## Commands

Known shortcuts include “Open Calculator”, “सफारी खोलो”, “neeche scroll karo”
and “नीचे स्क्रॉल करो”. Start general requests, typing and undo with “Canopy”
or “कैनोपी”. For example, “Canopy, type hello” and “कैनोपी, आज का मौसम दिखाओ”.
The client may pass `language_hint` as `auto`, `hi` or `en` in `live.start`.
Use a multilingual model for Hindi.

Leave about half a second of quiet at the end of a request. An interrupted
or oversized clip is discarded. The clip limit is 30 seconds including
pre-roll and silence. “Stop”, “रुको” and “ruko” interrupt without starting a
new command. Disable Live to end capture. Press Escape twice for the desktop
emergency stop.

## Tests

With the brain dependencies installed, run from the repository root.

```sh
python3 -m unittest discover -s brain/tests -p 'test_voice*.py'
```

These tests exercise framed audio, silence detection, interruption, desktop
dispatch and a temporary recognizer fixture. They use no microphone,
external transcription service or actual desktop input. Check speech
accuracy separately on the selected model and microphone.
