# Voice qualification

Canopy has two input paths. Replies, recognition feedback, and stop status are written in both.

| Path | User action | Result |
| --- | --- | --- |
| Reviewed speech | Choose **Record**, address Canopy, then choose **Review transcript**. Hold-to-talk can also supply the explicit capture intent where the control is available. | The recognized text fills the draft for editing and manual submission. Stop discards the recording. |
| Continuous listening | Enable **Voice (Mic)**. Address Canopy for a command. | A recognized, sufficiently clear command uses the active execution mode. Ambiguous speech asks for written confirmation. Continuous dictation requires opt-in and a reviewed, freshly observed editor. |

## Offline acceptance

- Reviewed speech preserves the written draft in English, Hindi and Hinglish. Empty results, a missing wake address, provider errors, and an input-device change discard the recording and show written feedback. Stale callbacks cannot replace the draft.
- Continuous listening uses measured audio levels and recognition evidence. Replay or malformed packets cannot extend its capture deadline. The server allows 15 seconds for the first valid packet and 1.5 seconds between valid packets. Missing audio closes admission and cancels pending work. A provider failure also ends listening. An empty final transcript asks for a retry or typed request and keeps listening.
- Standalone Stop phrases such as **Stop**, **रुको**, and **ruko** take precedence over transcription confidence and wake filtering. Stop invalidates pending recognition, planner work, or edit review. Apple Speech can recognize Stop from a partial during reviewed capture. The reviewed Whisper CLI recognizes it at review, and the current continuous recognition providers recognize it after the utterance endpoint.
- The offline fixtures use synthetic PCM, an injected input-device identity, and simulated WebSocket and editor replies. They establish routing and cancellation behavior without asserting real microphone accuracy or interruption latency.

Run the Python voice suites serially from the repository root. The Swift checks for this change run only the `CanopySpeech` target and `CanopySpeechTests` in a scratch package with worktree-local build and module caches and `--jobs 1`.

```sh
PYTHONPATH=brain/src python3 -m unittest discover -s brain/tests -p 'test_voice*.py'
PYTHONPATH=brain/src python3 -m unittest discover -s brain/tests -p 'test_continuous_voice_safety.py'
```

## Human Mac sign-off

Use a disposable editor and a configured local speech backend. Run each step separately with reviewed speech and continuous listening when applicable. Record the speech backend, selected input device and language, the written result, and whether a desktop effect was observed.

1. Submit a typed request such as `scroll down`, then say “Canopy, scroll down,” “कैनोपी, नीचे स्क्रॉल करो,” and “Canopy, neeche scroll karo.” In reviewed speech, check that the draft can be corrected before submission. In continuous listening, verify the intended action independently.
2. Test silence, a mistaken transcript, and background speech. Verify that an empty or ambiguous result shows written guidance and that a reviewed draft can be discarded without any input reaching the target.
3. During capture, unplug the current microphone or switch the input device. If a built-in microphone is available, check that capture does not migrate to it. Verify the interruption is visible and capture stays off until explicitly enabled again.
4. While a request is planning or waiting for edit approval, interrupt with the native Stop control or Esc×2. Repeat with “Stop,” “रुको,” and “ruko.” Check that any late transcript, approval, or provider response cannot cause a subsequent input. If a write had already begun, inspect its effect in the target.
5. Turn the microphone off and check that the capture indicator and activity stop. Speak again without enabling capture and verify there is no new transcript, planning, or desktop input.

Real-device acceptance remains open until these checks are performed on a Mac with the selected speech backend.

## Real-microphone qualification kit

Use `scripts/voice_qualify.py` with the 90-prompt corpus in `benchmarks/voice-trials-v13/corpus.json` (30 English, 30 Hindi, and 30 Hinglish prompts covering quiet and noisy rooms, corrections, and Stop).

1. **Consent first:** `python3 scripts/voice_qualify.py consent --speaker speaker-a`
   Recordings are stored under `~/Library/Application Support/Canopy/VoiceQualification` (never inside the git repository).
2. **Record or import clips:** `python3 scripts/voice_qualify.py record --speaker speaker-a --request-id vt-en-001 --condition quiet`
3. **Check coverage:** `python3 scripts/voice_qualify.py status`
4. **Score a session:** `python3 scripts/voice_qualify.py score --runs path/to/runs.json`
   Reports understood-before-editing accuracy, wrong actions, correction accuracy, and time to Stop.
5. **Delete all recordings in one command:** `python3 scripts/voice_qualify.py delete --yes`

## Hindi and Hinglish phrases marked for speaker review

The following Hindi and Hinglish Stop and date-correction phrases in `brain/src/canopy_brain/multilingual.py` should be reviewed by a native speaker during live qualification:

- **Hindi Stop (speaker review):** `रोको`, `रुको`, `रुको रुको`, `रुक जाओ`, `रोक दो`, `रुकिए`, `बंद करो`, `बंद कर दो`, `रद्द करो`, `छोड़ दो`, `बस करो`, `सुनना बंद करो`, `सुनना बंद कर दो`, `मैं संभाल लूँगा`, `मैं संभाल लूंगा`, `मैं संभाल लूँगी`, `मैं संभालता हूँ`, `मैं संभालता हूं`, `मैं संभालती हूँ`
- **Hinglish Stop:** `ruko`, `ruko ruko`, `roko`, `ruk jao`, `rok do`, `rukiye`, `band karo`, `band kar do`, `cancel karo`, `chhod do`, `chhodo`, `bas karo`, `sunna band karo`, `sunna band kar do`, `main sambhal lunga`, `main sambhal lungi`, `main sambhalta hoon`, `main sambhalta hun`, `main sambhalti hoon`, `nahi ruko`
- **Date corrections (only explicit weekday replacements reach `correct_date`):** `सोमवार..रविवार का/को/के लिए कर दो/करो`, `somvar..ravivar ka/ko/ke liye kar do/karo` (other `"no / actually / nahi ..."` phrases ask for the full request in writing).
