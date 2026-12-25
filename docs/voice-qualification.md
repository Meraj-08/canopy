# Voice qualification

Canopy has two input paths. Replies, recognition feedback, and stop status are written in both.

| Path | User action | Result |
| --- | --- | --- |
| Reviewed speech | Choose **Record**, address Canopy, then choose **Review transcript**. Hold-to-talk can also supply the explicit capture intent where the control is available. | The recognized text fills the draft for editing and manual submission. Stop discards the recording. |
| Continuous listening | Enable **Voice (Mic)**. Address Canopy for a command. | A recognized, sufficiently clear command uses the active execution mode. Ambiguous speech asks for written confirmation. Continuous dictation requires opt-in and a reviewed, freshly observed editor. |

## Offline acceptance

- Reviewed speech preserves the written draft in English, Hindi and Hinglish. Empty results, a missing wake address, provider errors, and an input-device change discard the recording and show written feedback. Stale callbacks cannot replace the draft.
- Live partial words appear in a read-only **Hearing** preview in the command panel and menu bar popover while speaking (Apple on-device Speech and any continuous backend emitting `live.transcript` with `final: false`). Partial text never starts an action and clears before the final text is shown for review and submission. Whisper CLI reports only the final transcript at review.
- Microphone choice binds the selected CoreAudio device ID on `AVAudioEngine` for Apple Speech, Whisper review (via `AVAudioEngine` + `AVAudioConverter` to 16 kHz mono PCM WAV when a non-default microphone is selected), and continuous capture (`AudioCaptureStreamer`). `VoiceInputDeviceMonitor` watches that exact device ID and stops capture on unplug or replacement without falling back to the system default. The Microphone picker is gated by `VoiceChoice.captureUsesSelectedMicrophone` (enabled by default now that capture binds the selected device).
- Standalone Stop phrases such as **Stop**, **रुको**, **ruko**, **band karo**, **bandh karo**, **बन्द करो**, **chhod**, **छोड़**, **mat karo**, and **मत करो** take precedence over transcription confidence and wake filtering. Stop invalidates pending recognition, planner work, or edit review. Apple Speech can recognize Stop from a partial during reviewed capture. The reviewed Whisper CLI recognizes it at review, and continuous recognition recognizes it on partials or utterance endpoints depending on backend.
- Sending, deleting, paying, and password/credential words trigger the same ask-first rule in English, Hindi (Devanagari), and Hinglish (Latin) across both Swift (`ActionRisk.swift`) and Python (`risk_words.py`, wired into `safety.py`, `review.py`, `decider.py`, `streaming_risk.py`, and `utterance.py`). Negations fail closed (still ask) for risk words, while Stop negations (`don't stop`, `ruko mat`, `रुको मत`) and dictated text do not trigger Stop. Shared parity pairs live in `protocol/risk-words-v1.json`.
- Replies remain written-only. No spoken replies, always-listening mode, or wake word are enabled.
- The offline fixtures use synthetic PCM, an injected input-device identity, and simulated WebSocket and editor replies. They establish routing, risk parity, and cancellation behavior without asserting real microphone accuracy, physical unplug behavior, or interruption latency.

Run the Python voice and shared risk suites serially from the repository root. Run the Swift checks through the shared lock:

```sh
PYTHONPATH=brain/src python3 -m unittest discover -s brain/tests -p 'test_voice*.py'
PYTHONPATH=brain/src python3 -m unittest brain/tests/test_continuous_voice_safety.py brain/tests/test_risk_words_shared.py brain/tests/test_decider.py brain/tests/test_streaming_risk.py
lockf -k /tmp/canopy-swift.lock swift test -j 4 --filter 'VoiceTests|ShortcutVoiceTests|VoiceChoiceTests|ActionRiskTests|VoiceDraftReviewTests|SettingsViewTests'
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

- **Hindi Stop (speaker review):** `रोको`, `रोको रोको`, `रुको`, `रुको रुको`, `रुक जा`, `रुक जाओ`, `रोक दो`, `रोक दीजिए`, `रुकिए`, `बंद करो`, `बंद कर दो`, `बन्द करो`, `बन्द कर दो`, `बंद कीजिए`, `बन्द कीजिए`, `रद्द करो`, `रद करो`, `छोड़ दो`, `छोड़ो`, `छोड़`, `बस कर`, `बस करो`, `मत करो`, `स्टॉप`, `कैंसल`, `कैंसल करो`, `सुनना बंद करो`, `सुनना बंद कर दो`, `सुनना बन्द करो`, `सुनना बन्द कर दो`, `मैं संभाल लूँगा`, `मैं संभाल लूंगा`, `मैं संभाल लूँगी`, `मैं संभालता हूँ`, `मैं संभालता हूं`, `मैं संभालती हूँ`
- **Hinglish Stop:** `ruko`, `ruko ruko`, `roko`, `roko roko`, `ruk`, `ruk ja`, `ruk jaa`, `ruk jao`, `rok do`, `rukiye`, `rokiye`, `band karo`, `band kar do`, `bandh karo`, `bandh kar do`, `cancel karo`, `stop karo`, `abort karo`, `chhod do`, `chhodo`, `chhod`, `bas kar`, `bas karo`, `mat kar`, `mat karo`, `sunna band karo`, `sunna band kar do`, `main sambhal lunga`, `main sambhal lungi`, `main sambhalta hoon`, `main sambhalta hun`, `main sambhalti hoon`, `nahi ruko`
- **Date corrections (only explicit, unambiguous weekday or relative-date replacements reach `correct_date`):** `सोमवार..रविवार का/को/के लिए कर दो/करो`, `somvar..ravivar ka/ko/ke liye kar do/karo`, `actually, yesterday/tomorrow/today`, `nahi, aaj wala`, `नहीं, आज वाला`, `nahi, beete kal wala`/`बीते कल वाला` (`Yesterday`), `nahi, aane wale kal ka`/`आने वाले कल का` (`Tomorrow`). Unsettled `kal`/`कल` and `parso`/`परसों` never insert the literal word as a date — they ask the user in writing to specify yesterday vs. tomorrow (or day before vs. after). Other `"no / actually / nahi ..."` phrases ask for the full request in writing.
- **Read requests about risky subjects:** open, find, search, read, show and scroll run without written confirmation even when the subject mentions an order, booking or payment, with the verb first or last (`order status dikhao`, `पेमेंट रसीद खोलो`). They still ask in writing when the request carries a send, delete or password word, a negation, a conjunction, or a chained `karke`/`करके`. Every resulting action is still checked on its own.
