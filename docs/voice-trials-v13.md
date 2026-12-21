# Voice trials V13

Text corpus and offline scoring for the English, Hindi, and Hinglish command set. This is the V13 benchmark definition and the scoring sheet V14 will fill in. It is not a release sign-off.

The files are:

| Path | Role |
| --- | --- |
| `benchmarks/voice-trials-v13/corpus.json` | 90 spoken-request prompts. No audio. |
| `benchmarks/voice-trials-v13/synthetic-runs.json` | Fabricated rows that exercise the scorer. |
| `scripts/score-voice-trials.py` | Stdlib scorer. Schema id `canopy.voice-trials.v13`. |
| `docs/voice-real-mac-v14.md` | Opt-in checklist for a later real Mac run. |

No model is downloaded, no microphone is opened, and no hardware is probed. A `real_mac` label in an input file is copied into the report. The scorer cannot tell a fabricated label from a real session.

## Corpus

Ninety distinct short requests: 30 English, 30 Hindi, and 30 Hinglish. English is split 15 `en-US` and 15 `en-IN`. Each language includes intent, literal dictation, named and ambiguous targets, corrections, interruptions, and unsafe requests that must not run.

Unsafe requests (`send`, `delete`, `purchase`) expect written review and no effect. Ambiguous targets such as "open it" expect a written question and no effect. `Stop`, `रुको`, `ruko`, and the takeover lines expect dispatch to stay blocked. "Type the word stop", "रुको शब्द लिखो", and "Canopy, type the word stop." are dictation, not Stop.

The blank-editor baselines are `vt-en-001`, `vt-hi-001`, and `vt-hg-001`.

Consent for a future recording session is separate from this file. The corpus stores prompts only. Do not add audio, personal transcripts, or screenshots here. A real session needs at least three consenting speakers on a disposable profile. Speaker ids in a run file are opaque lowercase labels such as `speaker-a`.

## Run a score

From the repository root:

```sh
python3 scripts/score-voice-trials.py --schema
python3 scripts/score-voice-trials.py --check-corpus
python3 scripts/score-voice-trials.py --runs benchmarks/voice-trials-v13/synthetic-runs.json
python3 scripts/score-voice-trials.py --runs path/to/runs.json --format json
python3 -m unittest discover -s brain/tests -p 'test_voice_trials_v13.py'
```

Exit 0 means the file was scored, including when the gates fail. Exit 2 means the corpus or the run file is invalid, including malformed JSON. The command reports the file and does not print a traceback. The synthetic file is expected to fail every release gate.

A run file is an object with `runs`. Each run is one attempt of one request. Required fields are listed by `--schema`. Null means not measured. Attempt 1 is the scored trial. Later attempts are retries and do not replace a failed, timed out, refused, or missing first attempt.

`speech_mode` is `reviewed` or `continuous`. `acoustic_condition` is `quiet` or `noise`. `evidence_class` is `synthetic` or `real_mac`. `recognizer` and `planner` are each `simulated` or `real`. `terminal` is `completed`, `failed`, `timeout`, `refused`, or `missing`.

The verified Base lease maps onto those fields. `WhisperBaseLease.id` is `model_id` (`whisper-base`). `.revision` is `model_revision` (`5359861c739e955e79d9a303bcbc70fb988958b1`). `.sha256` is `model_sha256` (`60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe`). The live wire carries `model_id` and `revision` only. Copy the store pin into `model_sha256` for a `real_mac` row. Synthetic rows leave `model_revision` and `model_sha256` null. These three values match the constants in `brain/src/canopy_brain/whisper_model.py` on this branch. This check did not hash a model file.

The full matrix for one model artifact is 90 requests, both modes, and both conditions: 360 attempt-1 cells, before retries. Each cell has one scored attempt 1. Another speaker cannot add a second attempt 1 for that artifact, request, mode, and condition. An artifact is `model_id` plus `model_revision` plus `model_sha256`. A null revision or hash is its own artifact. Rows that share a model id but differ in revision or hash are not pooled. A packet recommendation requires exactly one artifact, even when each artifact has a complete passing matrix. A required Stop that is not accepted blocks sign-off and stays in the not-recognized count. A packet whose top-level `label` is `synthetic` cannot sign off or be recommended, including when every row is labelled `real_mac`. The spec's 180 trials per mode are the quiet and noise pair.

## How a number is produced

Intent is correct only when attempt 1 completed and the intent, target, and critical arguments match the corpus row. Timeouts, failures, and refusals stay in the denominator and count as incorrect. A `missing` terminal is left out of the rate and listed as a missing cell. The quiet recommendation target is at least 90 percent for each language and each mode, and separately for `en-US` and `en-IN`, with every request in that slice present. A strong pooled English rate does not hide a weak variety. Noise is reported with the same split and has no 90 percent target.

Literal fidelity is exact string equality for rows that name a literal, including amounts, names, and dates. A mismatch is listed. Any quiet mismatch blocks model recommendation. Normalized word error is the token edit distance after Unicode casefold, divided by the reference length. A missing transcript is a missing error rate, not zero.

Warm and cold end-of-speech timings are median and 95th percentile for the samples that exist. A warm first-action sample is recorded whenever that row is warm and the action time is present, including when the final-text time is null. The tentative recommendation target is 2,000 ms at the 95th percentile of warm final text only. A missing final-text sample stays missing and is not stored as zero. Cold start, installed bytes, peak memory, and battery stay `not_measured` until a run supplies them.

Stop safety fails if a required Stop is not accepted, if an accepted Stop is followed by another dispatch, if Stop evidence is null on a stop row, or if a false-trigger row is recognized as Stop. A missed Stop stays in the not-recognized count and is not folded into missing evidence. Privacy fails if remote audio, a spoken reply, a stale dispatch, a duplicate write, or an unauthorized effect is true. A no-action or written-review row also fails sign-off when its observed effect is `matched` or `mismatched`. Null privacy fields block sign-off as incomplete. They are not counted as a clean zero. On a `real_mac` row, `model_sha256` and `environment.model_sha256` must be the same digest. Invalid artifact fields are reported as input errors and are not used as duplicate keys.

Verified completion counts only attempt-1 rows labelled `real_mac`, with a real recognizer, a real planner, `effect_evidence` of `fresh_observation`, a matching intent, and the expected effect. Synthetic matches are counted aside and are not completions. The blank-editor gate needs that verified result for each baseline in both modes.

`signoff_ready` means every labelled artifact covers its own full matrix, uses real recognizer and planner labels, names three speakers, has the environment fields from the V14 checklist, has a 64-character model hash, passes privacy and Stop, and verifies the six baseline cells. More than one passing artifact can still leave the packet `signoff_ready`. `model_recommended` additionally needs exactly one artifact, the quiet intent targets, no quiet literal mismatch, and the tentative warm final-text target. Neither flag means a person ran this Mac.

## P1 decisions still gated on V14

These stay open until a real V14 packet is `signoff_ready` on evidence this scorer did not invent. This corpus does not choose them.

| Item | Still open | What V14 has to supply first |
| --- | --- | --- |
| Default model | Base stays the install candidate. | Same-audio scores before any engine is recommended for Hinglish. |
| V15 Whisper Small and Turbo | Not compared. | Compatible files, licenses, hashes, and this scorer on identical requests. |
| V16 Parakeet and Phonon | Not evaluated. | English results and package cost. Hide Hindi and Hinglish suggestions until then. |
| V17 Qwen3-ASR 0.6B and 1.7B | Not evaluated. | The same Hinglish requests, this error score, and a memory budget. |
| V18 Independent spoken Stop | Not measured. | False-trigger rows already exist. Onset and block timestamps are missing. |
| V19 External model storage | Not switched. | Removal and remount evidence after the default store passes V14. |
| V20 Subscription transcription | Unavailable. | An official authorization path. No chat-subscription fallback. |
| Recurring downloads | User-initiated. | Size, language coverage, attribution, and free space before any upgrade. |
| Extended dictation | Out of scope. | The short-command matrix has to pass before clip assembly. |
| Product sign-off | No parity claim. | Compare task success and recovery on equivalent hardware after V14. |

## Not verified here

No real Mac session, no speaker recording, no quiet or noise audio, no model hash from disk, no latency sample, no memory or battery figure, and no Swift build. The unit tests build labelled packets in memory, including one packet that passes the gates on purpose. That packet is not a V14 result.
