# Typed decisions in Canopy Brain

`run` and `serve` default to `--decider local`. This uses in-process rules. A planner selection, API key, subscription or incoming session message cannot opt into a decision model.

## Choosing a model

For a trusted, already running vLLM server with a model served as `my-model`, try a dry run with the offline planner and loopback decisions.

```sh
canopy-brain run --text "open Notes" --local-only \
  --decider structured:vllm:my-model --decider-allow-text
```

The [vLLM structured output adapter](https://docs.vllm.ai/en/latest/features/structured_outputs/) requests JSON Schema at `http://127.0.0.1:8000/v1/chat/completions`. It sends no authentication header. Use a service you control that runs inference locally. Canopy cannot inspect what another process does with the data.

For [OpenAI Decisions](https://developers.openai.com/api/docs/guides/decisions), the complete set of opt-in flags is
`--decider openai:gpt-6-luna --decider-allow-text --decider-allow-paid`.
This permits **billable** calls with the process's `OPENAI_API_KEY` to `https://api.openai.com/v1/decisions`. The adapter sends one named predicate or choice per request. It validates the returned name, answer type, probability or choice distribution, model and token usage against the [API reference](https://developers.openai.com/api/reference/typescript/resources/decisions/methods/create). Local-only mode blocks this route. There is no fallback chain, endpoint override, environment proxy, redirect or retry.

Choose these settings at launch. With either model, `serve` requires a loopback host and a fresh `CANOPY_OWNER_TOKEN` of at least 32 characters without whitespace. An enabled decision model changes the session route digest. These flags grant no capture, microphone, desktop control, approval or planner permissions.

## Data and authority

Local checks run first. Stop, recognized date corrections, local risk flags, stale plans and missing evidence stay local. The optional model can raise a concern, reject speech, flag staleness or veto an otherwise supported result. A positive answer cannot establish an effect, grant permission or remove an approval. Canopy retains its own written replies.

The text opt-in covers only the following inputs for eligible checks.

- Speech receives the transcript, which can include a partial utterance in live mode.
- Action risk receives the command verb and element label. Command arguments stay local. The options are `routine`, `sensitive` and `uncertain`. Only `routine` leaves a locally low-risk decision unchanged.
- Staleness receives frame drift and whether a material revision was checked.
- Verification receives the expected and observed strings or an already verified step's evidence text.

The engine excludes frame and audio fields, planner history, app names from staleness checks, and arbitrary context keys. Recognized sensitive patterns, nonprintable text, fields longer than 1,024 characters and requests larger than 4,096 bytes fail closed. Pattern matching cannot identify every secret. Leave decisions local for sensitive tasks. The privacy audit records the route and character count without the content.

## Failure and cost

The per-call deadline defaults to two seconds. Set `--decider-timeout` to a positive number up to 30 seconds. Timeout, refusal, malformed data, missing credentials, insufficient budget or confidence below 0.8 cause a local conservative result. Risk requires review, plans are treated as stale, speech is ignored and verification fails. Cancellation propagates to the caller.

Decisions reserve against the same session token and USD limits as the planner before sending. Canopy uses its shared vendor estimates and settles valid responses against reported token counts. An uncertain attempt, including cancellation after reservation, stays charged against available capacity. These estimates are separate from a provider invoice. Stop cannot retract a request already sent.

Offline coverage in `brain/tests/test_decider.py` uses HTTP fixtures. It does not measure live accuracy, latency or billing.
