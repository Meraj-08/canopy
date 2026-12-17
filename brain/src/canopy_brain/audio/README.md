# Live microphone input

The desktop sends mono PCM16 at 24 kHz. Each authenticated live session
has its own speech detector, short pre-roll and utterance buffer. A new
speech onset interrupts pending work even before the words are recognized.
This can also happen if someone else speaks near the microphone. The brain
dispatches only final transcripts through the normal desktop action checks.

## Configure transcription

Choose one backend in the environment of the brain process. The automatically
launched brain inherits the environment of the macOS app. Restart the brain
after changing the configuration.

For offline transcription, install whisper.cpp and a multilingual model.
Set these paths to your local files before starting Canopy.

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
