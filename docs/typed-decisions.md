# Typed decisions in Canopy Brain

`run` and `serve` default to `--decider local`. This uses in-process rules. A planner selection, API key, subscription or incoming session message cannot opt into a decision model.

## Choosing a model

For a trusted, already running vLLM server with a model served as `my-model`, try a dry run with the offline planner and loopback decisions.

```sh
canopy-brain run --text "open Notes" --local-only \
  --decider structured:vllm:my-model --decider-allow-text
```

The [vLLM structured output adapter](https://docs.vllm.ai/en/latest/features/structured_outputs/) requests JSON Schema at `http://127.0.0.1:8000/v1/chat/completions`. It sends no authentication header. Use a service you control that runs inference locally. Canopy cannot inspect what another process does with the data.

For [OpenAI Decisions](https://developers.openai.com/api/docs/guides/decisions), the required action-risk flags are
`--decider openai:gpt-6-luna --decider-allow-text --decider-allow-paid`.
This permits **billable** calls with the process's `OPENAI_API_KEY` to `https://api.openai.com/v1/decisions`. The adapter sends one named predicate or choice per request. It validates the returned name, answer type, probability or choice distribution, model and token usage against the [API reference](https://developers.openai.com/api/reference/typescript/resources/decisions/methods/create). Local-only mode blocks this route. There is no fallback chain, endpoint override, environment proxy, redirect or retry.

Choose these settings at launch. With either model, `serve` requires a loopback host and a fresh `CANOPY_OWNER_TOKEN` of at least 32 characters without whitespace. An enabled decision model changes the session route digest. These flags grant no capture, microphone, desktop control, approval or planner permissions.

## Data and authority

In `run` and `serve`, the optional model checks action risk. Local rules run first. A locally low-risk action can send its command verb and element label. Command arguments stay local. The choices are `routine`, `sensitive` and `uncertain`. Only `routine` leaves the local decision unchanged. No response grants permission, establishes an effect or removes an approval. Canopy retains its own written replies.

### Optional yes/no check for plan age

On `serve`, add `--decider-allow-plan-age` to the decision model flags to ask “Is the plan too old to act on safely?” This is a separate launch-time opt-in. It changes the route digest and allows one additional, potentially billable request per eligible live planner mutation. A WebSocket client cannot enable it. Without the flag, the server makes no age request.

The only question input is `plan_age_ms`, an integer from 0 through 90,000 measured on the brain's monotonic clock from planner snapshot readiness to the action gate. It measures elapsed planning time. It does not estimate frame drift or the age of a screen capture. The decision receives no transcript, control text, pixels, action arguments or evidence. The configured planner still receives data under its own policy.

The question can run alongside the action-risk choice while the stream remains open. Speculative commands, written replies, instant shortcuts and previews never request a plan-age decision. A “yes”, invalid measurement, uncertain response or failed call stops the action. A “no” leaves all local authorization, fresh observation, target, approval and Stop checks in force. The server rechecks the observation and binding after the decisions return.

The library also supports speech and evidence predicates. The CLI voice input and goal verification paths do not send those questions to the decision model.

The engine excludes frame and audio fields, planner history, app names from staleness checks, and arbitrary context keys. Recognized sensitive patterns, nonprintable text, fields longer than 1,024 characters and requests larger than 4,096 bytes fail closed. Pattern matching cannot identify every secret. Leave decisions local for sensitive tasks. The privacy audit records the route and character count without the content.

## Failure and cost

The per-call deadline defaults to two seconds. Set `--decider-timeout` to a positive number up to 30 seconds. Timeout, refusal, malformed data, missing credentials, insufficient budget or confidence below 0.8 cause a local conservative result. Risk requires review, plans are treated as stale, speech is ignored and verification fails. Cancellation propagates to the caller.

Decisions reserve against the same session token and USD limits as the planner before sending. Canopy uses its shared vendor estimates and settles valid responses against reported token counts. An uncertain attempt, including cancellation after reservation, stays charged against available capacity. These estimates are separate from a provider invoice. Stop cannot retract a request already sent.

Offline coverage in `brain/tests/test_decider.py` and `brain/tests/test_incremental_execution.py` uses HTTP fixtures. It does not measure live accuracy, latency or billing.
