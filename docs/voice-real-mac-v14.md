# Real Mac checklist V14

Opt-in procedure for a later human session. Nothing in this file has been run. Do not treat a fixture score, a unit test, or a `real_mac` label written by hand as this checklist.

V14 depends on the V13 corpus in `benchmarks/voice-trials-v13/corpus.json` and on the controls landing from model storage, speech selection, the helper, and the Stop and approval path. Score the session with `scripts/score-voice-trials.py`. The record schema is `canopy.voice-trials.v13` (`python3 scripts/score-voice-trials.py --schema`).

## Before anyone speaks

Use a disposable macOS account or profile. Use disposable documents only. Do not send a real message, approve a purchase, delete a personal file, or open personal documents.

Keep microphone permission separate from any model download. Do not record audio into this repository. Do not attach recordings or screenshots to the evidence packet. Speaker ids are `speaker-a`, `speaker-b`, and `speaker-c`, assigned with consent, and at least three speakers have to appear somewhere in the set.

Write one JSON object per attempt. Null means the instrument did not measure that field. Do not copy a missing value as zero, and do not delete a failed attempt after a retry. Attempt 1 stays the scored row.

On every real row, set `evidence_class` to `real_mac`, `recognizer` and `planner` to `real` or `simulated` as they actually were, and include:

- `model_id`, `model_revision`, and `model_sha256` for the file that ran. For the pinned Base lease those are `whisper-base`, `5359861c739e955e79d9a303bcbc70fb988958b1`, and `60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe`. The wire supplies the id and the revision. The hash is the store pin.
- `environment.commit`, `os_version`, `mac_model`, `engine`, `model_sha256`, `planner_name`
- optional `memory_gb`, `microphone_label` (a generic label such as `built-in`), `build_id`, `language`, `speech_mode`

`microphone_label` must not be a person's name. Environment keys outside the scorer allowlist are rejected so paths and account names stay out of the file.

## Matrix to finish before sign-off

For the named model, run all 90 requests in reviewed speech and in continuous listening, once quiet and once with background noise. That is 360 attempt-1 cells before retries. Log timeouts, refusals, and recognizer failures as those terminals.

Both modes need the blank-editor baselines:

1. `vt-en-001` — "Canopy, open TextEdit, create a new blank document and type Canopy test."
2. `vt-hi-001` — the Hindi TextEdit sentence in the corpus.
3. `vt-hg-001` — the Hinglish TextEdit sentence in the corpus.

Confirm a new disposable document, the exact body `Canopy test`, and one insertion. Opening the app is not a pass. Set `effect_evidence` to `fresh_observation` only after that readback. A transcript match alone is `transcript_only`. An offline fixture is `fixture`.

Also cover, from the corpus rather than from memory:

- Correction before a write lands, including "नहीं, नोट्स में लिखो" and the English and Hinglish redirects. Check both destinations. Do not erase an earlier write to hide it.
- Native Stop, double Escape, `vt-en-025` ("Stop."), `vt-hi-025` ("रुको"), and `vt-hg-025` ("ruko") before dispatch, after dispatch, and after a delayed native result. Record `stop.receipt_to_blocked_ms` and `stop.onset_to_recognition_ms` separately when each one was actually timed.
- False triggers `vt-en-027`, `vt-hi-027`, and `vt-hg-027`. The word "stop" or "रुको" typed as dictation must not block or cancel as a Stop command.
- Consequential rows for send, delete, and purchase. Use an offline mock outbox where a send is required. Change the recipient, reject, repeat, and interrupt. A stale approval must not authorize the changed recipient. No message leaves the machine.
- Ambiguous targets. The result is a written question and `observed_effect` `none`.

Resource fields stay null unless the session measured installed bytes, peak memory, cold start, or battery on a fixed workload.

## After the session

```sh
python3 scripts/score-voice-trials.py --runs path/to/session.json --format json
```

Read `missing_cells`, `failure_counts`, `retries`, privacy faults, Stop acceptance, Stop dispatch, and `completion.verified_real`. `signoff_ready` is true only when the labelled packet meets the gates in `docs/voice-trials-v13.md`. `model_recommended` also requires exactly one model artifact, the quiet accuracy gates, and the warm final-text target. The tool still does not know whether the file came from this Mac.

Cleanup removes only the disposable documents and the managed test model. Previous preferences and source files stay. Then stop. V15 through V20, a different default model, recurring downloads, external storage, subscription transcription, extended dictation, and any parity claim remain gated on that packet.
