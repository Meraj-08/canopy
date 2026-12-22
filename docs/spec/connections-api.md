# Connections v1
Run the bundled Python with -m canopy_brain.connections and close stdin (or send one JSON object then EOF). One JSON object on stdout, exit 0 even for no model. Exit 2 for bad input. Python equivalent await canopy_brain.connections.discover_connections(...), dataclasses.asdict(result).

All inputs optional, default {}. Example
```json
{"check_online":"codex-app-server","stored_keys":{"openai-api":true,"anthropic-api":false},"verified_local":{"ollama-local":["qwen3:8b"]}}
```
check_online is ONE explicitly consented status destination, omit by default. No inference or billing consent implied. Optional managed_billing=true only with a separate explicit approval for that checked subscription. stored_keys maps API route IDs to metadata-only Keychain presence (omit if unknown, NEVER pass key data). verified_local maps local route IDs to exact independently verified local-only chat model IDs at the standard endpoints. Omit if unsure. Listing alone cannot prove no forwarding.

Response example (connections abbreviated)
```json
{"schema_version":1,"state":"no_model","recommended":null,"connections":[{"route_id":"codex-app-server","name":"Codex","recipient":"OpenAI","local":false,"installed":true,"signed_in":null,"key_stored":null,"usable":false,"code":"consent_required","detail":"Allow a status check with OpenAI.","models":[],"provider_spec":null}]}
```
state ready or no_model. recommended is nullable route_id, local first then approved subscription. provider_spec is nullable exact vendor:model for usable rows. models is a string array of observed IDs. installed, signed_in and key_stored are nullable (unknown or inapplicable). Use detail for guidance. Refresh on changes and discard stale results. No automatic activation, fallback or grants. Model generation is always untested. Before online use confirm recipient, actual shared content and billing separately. API keys cannot be verified by this service.

IDs ollama-local, lmstudio-local, vllm-local, codex-app-server (also covers codex-acp), claude-code (unsupported), antigravity-acp (Gemini via agy), grok-acp, openai-api, anthropic-api, gemini-api, openrouter-api, deepseek-api. Only codex-app-server, antigravity-acp and grok-acp accept check_online.

## Status handling
- ready means metadata checks passed, never a completed test prompt.
- consent_required means the executable is installed but the provider has not been contacted. signed_out, limit_reached, offline and wrong_version are separate repair states. not_installed means no supported executable or runtime detected. unsupported covers Claude consumer plans and standalone Gemini CLI without Antigravity.
- billing_unverified, quota_unknown, model_unverified and unknown block use. For Codex, Antigravity and Grok, billing_unverified with signed_in true and nonempty models invites a single provider-specific extra-credit agreement. Other failures cannot be bypassed by agreement.
- key_unknown, key_missing and key_unverified distinguish missing evidence, absent key and present key. No key value is accepted.
- access_denied, no_model and local_unverified cover protected catalogs, empty or missing models and unconfirmed local execution. Only supply verified_local from fresh independent evidence for a local-only chat model. Fixed HTTP endpoints are 127.0.0.1 ports 11434, 1234 and 8000 respectively for Ollama, LM Studio and vLLM, path /v1/models.
- For a local_unverified row, “This Mac” is the intended destination, not a guarantee. Do not show the row as safe to use until verified. OpenRouter requires a separate concrete upstream disclosure before use.

Use a clean child environment with trusted absolute executable search paths and no credentials. Never put keys in stdin, command arguments or logs. Read stdout asynchronously until EOF. Limit input to 64 KiB. Ignore unknown fields, treat unknown statuses and nonzero exits as unavailable. No settings or grants are written.

## Codex integration evidence
OpenAI describes third-party product integrations and ChatGPT sign-in managed by the local App Server at https://openai.com/index/unlocking-the-codex-harness/ and https://developers.openai.com/codex/app-server/ (Authentication). Use only that managed flow, never transfer account tokens to Canopy. These pages do not guarantee that a particular account has quota or that extra usage will be free.

## Swift
Share one ModelConnectionService(repoRoot: root) per session. Use try await service.discover() to look offline. After explicit approval only, pass checkOnline: .codex, .antigravity or .grok. Pass creditsApprovedFor: .codex, .antigravity or .grok only after the credit notice for that company is accepted. A mismatch with checkOnline is ignored. Pass verifiedLocal: [routeID: [modelID]] only from independent local chat evidence. Pass answered: PlannerModelSelection only for an exact successful reply in this session. Call await service.cancel() on dismissal or changed permissions.

ModelConnectionReport.connections preserves wire order. recommended and recommendationReason indicate the next setup choice, including a saved key or a plan needing credit agreement. They never authorize a request. hasUsableModel is separate. Only working denotes a matching reply. Per row use id, name, recipient, local, installed, signedIn, keyStored, code, detail, models, needsCreditAgreement, usable and selection. No keys or settings are written.

## Vendor review and billing update (supersedes earlier billing notes)
- OpenAI describes third-party integrations and Codex-managed ChatGPT sign-in at https://openai.com/index/unlocking-the-codex-harness/ and documents application use at https://developers.openai.com/blog/codex-as-a-platform and https://developers.openai.com/codex/app-server/.
- Google documents agy acp, including personal account login and external editor clients, at https://antigravity.google/docs/cli/acp/ and the modelProvider and gcp settings at https://antigravity.google/docs/cli/reference/. Unverified terms for a general desktop assistant outside editors.
- xAI documents ACP tool integration with an existing local login at https://docs.grok.com/build/cli/headless-scripting and extra usage at https://docs.grok.com/build/agents-window/help/models-and-usage/usage-limits. Unverified terms for using a consumer plan for this particular desktop assistant.
- Anthropic consumer plans remain unavailable. https://code.claude.com/docs/en/legal-and-compliance
- These pages describe integrations, not an individual approval of Canopy. Review unverified terms before public release. Only official vendor-managed authentication, never exported credentials.

## Approval contract
Check sign-in alone never grants extra spending. When needsCreditAgreement is true, show the row detail in the Use sheet. Only Use grants the checked plan permission for extra credits. Persist by provider in Preferences, allow revocation in Settings, and pass the matching approval on later checks. No global approval. Recheck after the click with check_online set to the same route and managed_billing true. Only proceed if the chosen exact model remains eligible. A missing or exhausted quota, unverified subscription, API key override, or unconfirmed model blocks the plan. Grok custom config.toml may contain API keys and is never opened by Canopy during discovery. If present, the plan cannot be verified. No switching to an API key.
