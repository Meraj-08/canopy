# Offline voice and interruption qualification

Use an existing Canopy Python environment from the repository root.

```sh
python scripts/offline_voice_matrix.py
PYTHONPATH=brain/src python -m unittest brain.tests.test_offline_voice_matrix brain.tests.test_voice_trials_v13 brain.tests.test_voice_language_qualification brain.tests.test_interruption_takeover brain.tests.test_receipt_benchmark
```

The JSON report has three independent sources of evidence. Exit 0 means the offline probes completed, 1 flags a Stop routing mismatch, and 2 signals invalid input or a failed simulation invariant. Packet failures remain in the report even on exit 0.

* **Text routing** runs the production final utterance classifier on the [V13 prompts](voice-trials-v13.md). Each of 90 prompts appears in reviewed and continuous contexts with quiet and noise labels. Reviewed sets push-to-talk. No acoustic evidence is supplied. Both acoustic labels use the same text. A request for written confirmation is a route, never an executed intent. For required Stops, monotonic nanoseconds measure classifier execution and, separately, cancellation of a pending WorkflowRunner ticket after simulated receipt. A stale resume must fail without dispatch. These intervals exclude speech recognition, audio transport, and native dispatch.
* **Packet scoring** uses the V13 validator and scorer on the bundled synthetic packet or a disposable V13 JSON file supplied with `--runs`. Each artifact and evidence/actor combination has its own 360-cell denominator. Retries and missing trials cannot fill a first attempt. Accepted required Stops contribute supplied onset-to-recognition and receipt-to-dispatch-blocked milliseconds independently. Missing values stay missing. A reported block time does not excuse subsequent dispatch. The bundled example has eight populated first attempts, one retry, one dispatch after acceptance and one false trigger. Its times are fabricated. No label verifies live speech.
* **Simulated TextEdit** starts at the three structured blank-editor baselines, independent of transcript routing. A mandatory confirmation in WorkflowRunner feeds only an in-memory append operation. The in-memory ActionJournal guards identical effects across runner instances. Immediate and lost replies each require one exact insertion. After loss, retries remain blocked, a late ordinary receipt cannot resolve uncertainty, and matching readback permits reconciliation once. Mismatched readback fails.

For ordering probes, the fixture maps takeover, sleep and disconnect to PermitIssuer session revocation. It advances a synthetic clock past expiry and models display identity and accessibility availability locally. A stale ticket is tried again during a fresh review. Only the new permit and ticket can insert. The probes do not exercise macOS listeners, native approval, actual TextEdit, focus changes, accessible UI layout, or speech models. W5 and #360 native behavior needs separate validation. No interaction board set was present in the checkout for a board-by-board comparison.
