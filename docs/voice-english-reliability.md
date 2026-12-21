# English voice reliability

A clarification before target admission arrives as written voice feedback. The Mac client displays it without marking a task failed or releasing an execution grant. The user can repeat with the wake phrase or type. Failures after target observation still clean up the pending turn. A mismatched route, Stop, microphone loss, and recognizer failure still close capture.

The local Whisper adapter accepts its structured JSON output only. Missing, malformed, or invalid transcript files fail with written feedback rather than treating stdout as speech. A confirmed model identity, explicit wake gate, 0.85 minimum token confidence, and the original acoustic limits still govern command admission. English feedback distinguishes a missing address, low confidence, and a noisy signal without echoing uncertain words.

A date replacement still requires a directed utterance, a live goal, and passing evidence. It can now acknowledge a correction or ask for the corrected goal in writing. Explicit literal dictation handles polite phrasing and still checks the fresh editor and requires written approval. Bare Stop retains priority. Longer conversational takeover phrases wait for the final transcript so a longer sentence beginning with that phrase does not trigger Stop from the new alias.

## Reproduce the paired fixtures

Use the signed local helper and official multilingual Base with the pinned SHA-256. Run the necessary Swift probes serially. Keep the temporary input directory private. Each file contains synthetic stock-voice speech generated without playback.

Use the candidate `scripts/run-english-voice-subset.py` in an isolated checkout of the tested base `5634ca2da120acaf3beffb1363de6ee33ca85688` to capture the baseline. This runs the base production recognition, routing, and reviewed speech code. Use the same helper, model, and bank at the candidate tip. The held-open synthetic stream sends silence during recognition so the microphone watchdog is exercised without manufacturing a disconnected microphone at the end of each clip.

```sh
run_dir=$(mktemp -d)
# Both checkout paths, the helper, and the model must already exist.
common=(--helper "$helper" --helper-sha256 "$helper_sha256" --model "$base_model" --keep-stream-open)
python3 "$before/scripts/run-english-voice-subset.py" "${common[@]}" \
  --pcm-bank "$run_dir/core-pcm" --capture-pcm --output "$run_dir/before.jsonl"
python3 "$after/scripts/run-english-voice-subset.py" "${common[@]}" \
  --pcm-bank "$run_dir/core-pcm" --output "$run_dir/after.jsonl"
python3 "$after/scripts/score-english-voice-subset.py" "$run_dir/after.jsonl" \
  --baseline "$run_dir/before.jsonl"
```

For the separate holdout, copy `benchmarks/voice-trials-v13/english-holdout.json` into the isolated baseline checkout and repeat using a new PCM bank and the `--holdout` switch on both scripts. The scorer also accepts separate reviewed and continuous journals for each side. Its comparison requires identical cells, input PCM hashes, corpus, helper, model, and continuous idle-packet settings. A safe written refusal is separate from a matching command. A draft needs human review and provides no application effect evidence.

## Measurement limits

The fixtures run the signed Whisper binary, actual continuous Python recognition and routing, and the Swift reviewed transcript decision against synthesized audio. They use an in-memory editor review and never dispatch to the desktop. They do not establish microphone accuracy, user-visible response timing, native editor effects, or the V14 human qualification gate.

### Review a low-confidence continuous command

With **Local only** enabled and English selected for the verified local Whisper
route, the listening HUD can offer **Review voice suggestion**. It appears only
for an addressed, final utterance with passing acoustic evidence that missed
recognition confidence. A matching, safe foreground accessibility window and
working focus notifications are required.

Only fixed app-launch and scroll command IDs cross the authenticated local
socket. The suggestion stays hidden until you choose to review it. You can edit
it to a supported command and submit through the usual preview or run button.
The normal action permissions and approvals still apply. Discard, Stop, focus
change, context loss, and the 20-second review deadline clear the suggestion.
Drive keeps its human-takeover controls and uses the ordinary written refusal,
as do private conversations.

Replay the same captured recognition outputs and verify the same PCM through the
production VAD and offer selection. This diagnostic makes no recognizer calls and
writes no new score:

```sh
PYTHONPATH=brain/src python scripts/replay-english-review-offers.py \
  --journal /path/to/final-continuous.jsonl --pcm-bank /path/to/pcm
```

The measured Base journal yielded six matching offers in 60 continuous cells
and zero different offers. The 60 reviewed cells already had the reviewed-input
path. The six were both Calculator and Safari conditions, quiet scroll down,
and noisy Preview. The replay assumes the native privacy/focus prerequisites
and measures potential offers. It does not measure reveal, user correction,
actual dispatch, or verification of any desktop effect.
