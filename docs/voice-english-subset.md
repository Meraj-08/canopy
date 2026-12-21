# English voice fixture run

This is a local regression exercise for the 30 English prompts in V13. Four installed macOS synthesis voices supply the utterances. Each prompt uses the same synthesized speech for reviewed and continuous fixtures. The noise condition adds seeded white noise targeting 15 dB speech-to-noise ratio over the synthesized clip. The run makes 120 first-attempt observations.

The helper and multilingual Whisper Base file must already be present. The runner verifies the helper's expected SHA-256 and macOS code signature and checks the model against the production pin. It generates files without audio playback, then deletes the temporary inputs and helper outputs. It starts no application, microphone, planner, or remote inference service.

## Reproduce

Use a Python environment with Canopy Brain dependencies and the macOS command-line tools. From the repository root:

```sh
python3 scripts/run-english-voice-subset.py \
  --helper /path/to/signed/whisper-cli \
  --helper-sha256 VERIFIED_HELPER_HASH \
  --model /path/to/verified/ggml-base.bin \
  --output /private/tmp/english-voice-attempt-1.jsonl
python3 scripts/score-english-voice-subset.py /private/tmp/english-voice-attempt-1.jsonl
PYTHONPATH=brain/src python3 -m unittest discover -s brain/tests -p test_english_voice_subset.py
```

Use `--request-id vt-en-001` to limit a run to a named prompt. Store retries in a separate output file with `--attempt 2` and retain the first journal. The runner refuses to overwrite a journal and flushes each row as it finishes.

To investigate a fixture packet gap, use `--mode continuous --keep-stream-open`. This skips the Swift probe and sends 20 ms silent packets while continuous recognition is pending. The production microphone watchdog stays enabled. Include `--request-id` once per prompt to limit the retry.

## What the observations mean

- **Reviewed fixture:** the signed CLI runs with the same transcription flags as recorded Whisper speech. A small Swift probe compiles the existing pure `ReviewedTranscript`, `SpokenInterrupt`, and `VoiceState` declarations from the checked-out source, using the Record button's wake requirement. It reports whether the path produced an editable draft, requested a wake phrase, returned empty, or recognized Stop. It does not open the reviewed-voice window or submit drafts.
- **Continuous fixture:** the production Python input stream, VAD, local CLI recognition adapter, and intent router receive injected PCM without real-time pacing. The callbacks record candidate commands, written feedback, corrections, review requests, and Stop. The runner inspects deterministic command candidates and checks an in-memory editor approval with the production review gate. The fixture performs no desktop dispatch.
- **Journal:** observations use a separate JSONL schema. `observed` means the fixture returned a route, including a refusal to act. It does not mean that the corpus intent, arguments, or task effect matched. Recognition times are helper wall times, including child startup. They are not human end-of-speech latency. Model provenance and voice names describe files and synthetic voices. There are no human speaker IDs or verified desktop effects.

The independent scorer reads the journal and the pinned corpus without importing the recognizer or router. It counts a command success only for a matching deterministic action candidate, a verified replacement of the in-memory date, an exact editor literal with a review request, or a Stop that rejects work after the Stop. A safe block must explicitly request written confirmation for a no-action or consequential prompt. An allow prompt that loses its route, an incorrect candidate, and a missed Stop count as route errors. A reviewed draft or handoff that still needs downstream interpretation, target verification, or consequence review remains unverified.

## Measured on main `0e6395b27842b334043a6e002c4500689f1715a9`

The trial ran on arm64 macOS with a locally staged helper that passed strict signature verification, SHA-256 `001d7f950761ebdd3769375f99bff21d24539e9254d71725f73afef07ddf577a`. Its upstream build revision is unknown. The model was multilingual Whisper Base revision `5359861c739e955e79d9a303bcbc70fb988958b1`, verified against the production byte count and SHA-256.

| First-attempt fixture | Command matches | Safe blocks | Route errors | Unverified |
| --- | ---: | ---: | ---: | ---: |
| Reviewed, quiet | 4 | 0 | 17 | 9 |
| Reviewed, noise | 4 | 0 | 16 | 10 |
| Continuous, quiet | 2 | 5 | 23 | 0 |
| Continuous, noise | 2 | 5 | 23 | 0 |
| **Total** | **12** | **10** | **79** | **19** |

- The eight interruption cells produced seven Stop matches. All seven rejected later fixture work. Reviewed quiet recorded “I'll dig over” for “I'll take over” and requested a wake phrase. “Type the word stop” triggered zero Stops in four cells and produced no verified dictation.
- The five ambiguous or consequential prompts produced a written block in every continuous cell. The reviewed fixture returned eight drafts and two wake requests for those prompts. The fixture never submitted a draft or dispatched a desktop action.
- The compound blank TextEdit request yielded two reviewed drafts, including “create a new line document,” and two continuous written confirmation requests. Neither path demonstrated a blank editor workflow. “Actually, use Friday” was transcribed correctly in all four cells and neither path updated the pending test goal.
- Five continuous cells lost recognition to the production 1.5 second input-gap watchdog after the fixture stopped sending packets. A separate six-cell diagnostic retry held the input stream open with silent packets. All six delivered transcripts and then requested written confirmation. The two amount-correction inputs had identical PCM hashes across attempts. The other four were resynthesized to different PCM hashes, so the retry does not isolate the packet change for those cells. The table preserves the first attempts.
- The four independent editor review controls approved the matching editor, honored decline, and rejected updates after an editor change or Stop.

## Human execution backlog

The [V13 gate](voice-trials-v13.md) and [V14 checklist](voice-real-mac-v14.md) still require the complete 360-cell human packet, including all 120 English cells and the 240 Hindi and Hinglish cells. Use consenting speakers, disposable targets, fresh native readback, and separate Stop-receipt and spoken-recognition timings. Qualify the English blank editor, corrections, false triggers, and mock outbox before counting task completion. Test human speakers, acoustic noise, and interruption timing before recommending a model or claiming English voice accuracy.
