# Bring Your Own Subscription (BYOS) Architecture for Canopy on macOS

**Architecture specification and design decision record · 25 December 2026 · local documentation only**

**Decision.** Canopy supports Bring Your Own Subscription (BYOS) strictly by delegating authentication and inference to the user's unmodified, locally installed vendor CLIs (`codex`, `agy`, `grok`) using **provider-matched isolation boundaries** — never blindly overriding `HOME` for a Keychain-backed CLI — combined with **four-layer tool lockdown**, **two-phase process separation (Phase A interactive login vs. Phase B `sandbox-exec` deny-default runtime)**, and **per-provider `flock` serialization**. Specifically:
- **Codex (`codex`)** isolates via `CODEX_HOME` + `cli_auth_credentials_store = "file"` (`0700` dir, `0600` `auth.json`), with **zero** macOS Keychain or `/usr/bin/security` access in Phase B.
- **Grok Build (`grok 1.0.116`)** stores credentials file-backed under `~/.grok/`, and uses macOS `security-framework` **only** for TLS certificate trust (never Keychain storage) — so isolating via `HOME=~/Library/Application Support/Canopy/Grok/home` + `--no-leader` / `--leader-socket` is safe, eliminates personal `config.toml` BYOK contamination, and needs **zero** Keychain or `/usr/bin/security` access in Phase B.
- **Antigravity (`agy 1.6.2`)** stores credentials in macOS login Keychain via `zalando/go-keyring` (`/usr/bin/security` -> `login.keychain-db`, shared silently across Antigravity App, IDE, and CLI) and natively isolates config, custom agents, MCP servers, settings, logs, and work via `--gemini-dir`, `--app-data-dir`, and `--include-default-customizations=false` (accepted by `agy acp` only) **without overriding `HOME`**. Preserving real `HOME` fixes the live `SecurityAgent` (`loginKC.bundle`) crash (`"A keychain cannot be found to store “%1.”"`), and Phase B uses an explicitly analyzed, narrowly scoped Keychain exception solely for `agy` (never for Codex or Grok) alongside `excludeDefaultComponents: true` + `tools: []` tool stripping.
- **Claude Code (`claude-code`)** remains disabled for ordinary tasks pending [authenticated isolation](#claude-code-offline-qualification). The built-in planner uses an explicit `anthropic-api` key. Only the separate opt-in external handoff can use a native Claude Code session.

No vendor OAuth tokens, session cookies, or vendor Keychain items are ever read, parsed, copied, or proxied by Canopy.

[Executive Decisions](#1-executive-decisions) · [Current State Audit](#2-current-state-in-canopy) · [ADE Reference Patterns](#3-how-ades-handle-byo-subscriptions-on-macos) · [Canopy Security & Sandbox Boundary](#4-canopys-requirements-beyond-a-coding-ade) · [Provider Matrix & Lifecycles](#5-provider-by-provider-design-matrix-and-lifecycles) · [Keychain Root Cause](#6-root-cause-live-macos-keychain-sign-in-error-securityagent--loginkcbundle) · [Phased Implementation Plan](#7-phased-implementation-and-verification-plan)

| Scope | Baseline |
| --- | --- |
| Repository & Branch | Canopy, local branch `orchestrator/canopy-149/byo-subscriptions-architecture` branched from `orchestrator/canopy-149/root` |
| Inspected Revision | `774dbbcc` (`origin/main` at inspection) |
| Platform Scope | macOS 14+ (Apple Silicon & Intel), signed Developer ID release builds and ad-hoc local dev builds |
| Evidence Boundary | **Observed** = verified directly in Canopy source at `774dbbcc`. **Reported** = verified offline/forensic engineering evidence from parallel sessions (`canopy-123` PR #153 & live Keychain disk/code forensics; `canopy-148` offline verification on `agy 1.6.2` and `grok 1.0.116`). **Proposed** = architectural requirement or decision. |
| Related Work | Draft PR #153 (Codex BYOS), Draft PR #155 / Issue #122 (`agy 1.6.2` & `grok 1.0.116` BYOS), `docs/canopy-target-architecture.md` §5 |

---

## 1. Executive Decisions

Every decision below resolves a concrete failure mode observed in ADEs, macOS security primitives, Canopy's codebase, or verified vendor CLI behavior.

| ID | Decision | Rationale | Alternative Rejected |
| --- | --- | --- | --- |
| **D1** | **Unmodified vendor CLI delegation only.** Canopy invokes user-installed `codex`, `agy`, and `grok` binaries via documented protocols (`codex app-server`, ACP v1). Canopy never implements vendor OAuth clients, scrapes cookies, or reads credential files. | Preserves vendor ToS compliance, native token refresh, and zero vendor credential custody inside Canopy. | Custom OAuth / token extraction (violates ToS, breaks on rotation, expands secret blast radius). |
| **D2** | **Provider-matched isolation — NEVER override `HOME` when a CLI uses macOS Keychain.** Use `CODEX_HOME` + `cli_auth_credentials_store="file"` for Codex; use `--gemini-dir` + `--app-data-dir` + `--include-default-customizations=false` with **real `HOME` preserved** for `agy 1.6.2`; use isolated `HOME` + `--no-leader` / `--leader-socket` for `grok 1.0.116` (which does not use Keychain storage). | Directly resolves the live `SecurityAgent` (`loginKC.bundle`) crash caused by overriding `HOME` on `agy`, while fully isolating personal `config.toml`, MCP servers, hooks, skills, and BYOK overrides across all three CLIs. | Uniformly overriding `HOME` for every CLI (breaks `Security.framework` / `login.keychain-db` on `agy`). Uniformly sharing global `~/.codex` / `~/.grok` (leaks personal MCPs/hooks/API keys and causes `key_override_unknown`). |
| **D3** | **Minimal per-provider Phase B Seatbelt exceptions — zero Keychain for Codex & Grok; explicitly bounded `/usr/bin/security` exception for `agy 1.6.2` only.** | Codex (`cli_auth_credentials_store="file"`) and Grok (`~/.grok/` file-backed, TLS-only `trustd`) require **zero** `SecurityServer` or `/usr/bin/security` access in Phase B. `agy 1.6.2` uses `zalando/go-keyring` (`/usr/bin/security` -> `login.keychain-db`); blocking `/usr/bin/security` breaks `agy`'s Keychain lookup and creates split-brain auth if login wrote to Keychain (full security trade-off in §4.2.2). | Punching `SecurityServer` + `/usr/bin/security` holes globally across all providers (needlessly weakens Codex and Grok). Relying on Seatbelt errors to force undocumented file fallback on `agy` (causes Phase A/B auth split-brain). |
| **D4** | **Two-phase process split: Phase A (unsandboxed interactive sign-in) vs. Phase B (`sandbox-exec` deny-default discovery & inference).** | Interactive browser OAuth requires LaunchServices browser launch (`open`) and ephemeral `127.0.0.1` loopback callback listeners. Discovery and inference need none of those privileges and must execute under deny-default Seatbelt confinement. | Running login inside the strict inference sandbox (blocks browser launch and callback listener). Running inference unsandboxed (violates Canopy's OS containment guarantee). |
| **D5** | **Four-layer tool lockdown + mandatory `plan_isolation_verified(route_id)` gate.** | Unlike a coding ADE where shell/file/MCP tools are the product, Canopy's BYOS planner must emit **plain-text Canopy commands only** (or only Canopy's paired MCP tools in external-agent mode). Any built-in CLI tool execution is a P0 sandbox escape / exfiltration vulnerability. | Prompt-only instructions or protocol denial alone (insufficient if a CLI executes built-in tools server-side without client permission). |
| **D6** | **Per-provider exclusive lock (`flock`) around auth, refresh, and inference.** | Prevents concurrent OAuth refresh-token rotation races between background Settings checks, reply checks, and live planner turns. | Unlocked concurrent spawns against one `auth.json` or keyring slot (causes `invalid_grant` / dropped logins). |
| **D7** | **Canonicalize Codex route ID to `codex-app-server` (with uniform alias handling across Swift and Python) and fix Grok ACP auth method (`grok.com`, not `cached_token`).** | Observed drift at `774dbbcc`: five Swift files only recognize `codex-acp` while `ModelAccountCheck` and `connections.py` emit `codex-app-server`; and `subscription_grok.py` checks `cached_token` whereas `grok 1.0.116` advertises `grok.com` and `xai.api_key`. | Leaving unaligned route strings or stale ACP method IDs (silently breaks consent disclosure, diagnostics, and Grok authentication). |
| **D8** | **Two strictly separated agent directions; Claude Code runs its own agent loop only; explicit shared-keyring logout UX for `agy`.** | Anthropic policy prohibits third-party consumer `claude.ai` OAuth routing (`claude-code` stays fail-closed; `anthropic-api` uses Keychain API key; opt-in local Claude Code external agent calls Canopy over MCP). Separately, because `agy` shares macOS login Keychain with Antigravity App/IDE, Canopy's **Disconnect** must not run `agy logout` silently, and **Sign out of Antigravity** must warn that it signs out Antigravity CLI/IDE on this Mac. | Routing Canopy planner calls through Claude consumer OAuth (ToS violation). Silently running `agy logout` when disconnecting Canopy (unexpectedly logs the user out of Antigravity IDE/App). |

---

## 2. Current State in Canopy

**Observed in source at `774dbbcc`.** Canopy already has substantial BYOS scaffolding across Python (`brain/src/canopy_brain/`) and Swift (`Sources/Canopy/` and `Sources/CanopyBrainClient/`), intentionally gated closed until tool isolation and OS sandboxing are verified.

### 2.1 Existing Python Subscription Stack

| Component | Path | Observed Behavior at `774dbbcc` | Gaps / Blockers |
| --- | --- | --- | --- |
| Contract & CLI bridge | `brain/src/canopy_brain/subscription.py` | Defines `SubscriptionAdapter` protocol (`discover`, `complete`, `aclose`), `SubscriptionError` (sanitized, no raw payloads), `_provider_environment()` allowlist, `login()`, `open_adapter()`, and `bridge()` (`schema_version=1`). | `plan_isolation_verified` is not defined yet on `main` (so `connections.py` & `connection_reply.py` fail closed with `tools_unverified`). `_provider_environment()` omits `CODEX_HOME`, `XDG_DATA_HOME`, `XDG_CACHE_HOME`, `XDG_STATE_HOME`. |
| Route policy & readiness | `brain/src/canopy_brain/provider_routes.py` | Pure, IO-free `select_route()` validating cloud consent, identity (`Identity.SUBSCRIPTION`), billing (`Billing.INCLUDED`), `no_paid_fallback` vs. explicit `allow_provider_managed_billing`, `quota_available`, `exact_routing`, and ACP v1 `session/set_config_option` model pin confirmation. | Solid foundation; keep pure and IO-free. |
| Codex adapter | `brain/src/canopy_brain/subscription_codex.py` | Drives `codex app-server --listen stdio://` with `-c model_provider="openai"`, `-c mcp_servers={}`, `-c web_search="disabled"`, `-c features.shell_tool=false`, `-c features.view_image=false`, `-c features.hooks=false`, `-c features.multi_agent=false`, `-c features.memories=false`. Supports `account/login/start` (`chatgpt` / `chatgptDeviceCode`), `account/read`, `account/rateLimits/read`, paginated `model/list`, ephemeral `thread/start` + `turn/start` in `0o700` tempdir, rejects `FORBIDDEN_CODEX_ITEM_TYPES` and any server->client approval/tool request. | On `main`: no `sandbox-exec`, no isolated `CODEX_HOME`, no `cli_auth_credentials_store="file"`. **In Draft PR #153 (reported by `canopy-123`):** already adds `codex_profile.py` (`0o700` dir under `Codex/home/.codex/`), forces `cli_auth_credentials_store="file"` (`:608,738`), and denies `SecurityServer` in `_SANDBOX` (`:617-635`). |
| Antigravity adapter | `brain/src/canopy_brain/subscription_antigravity.py` | Drives `agy login`, `agy login --status`, `agy usage --json`, and ACP v1 over `agy acp --stdio --disable-telemetry --include-default-customizations=false --sandbox`. Strips 10 Gemini/Vertex/ADC env vars. Rejects `modelProvider == "gemini"` and AI-credit/PAYG overages. | On `main`: `_start_acp()` hard-fails with `tools_unverified` whenever `process_factory is None` (`:1185`). **In Draft PR #155 (`canopy-148`):** `agy_profile.py:217-261` overrode `HOME` and wiped non-`.gemini` dirs, causing the live `SecurityAgent` (`loginKC.bundle`) crash during `agy login` (`agy_bridge.py:400-406`). Fix: switch to `--gemini-dir` + `--app-data-dir` + `--include-default-customizations=false` with real `HOME` preserved (see §5.2 & §6). |
| Grok Build adapter | `brain/src/canopy_brain/subscription_grok.py` | Drives `grok login --oauth` / `--device-auth`, `grok usage --json`, and ACP v1 over `grok agent --no-leader stdio`. Sets 19 `_ISOLATION_ENV_OVERRIDES` (`GROK_SANDBOX=strict`, `GROK_WRITE_FILE=0`, `GROK_WEB_FETCH=0`, `GROK_*_MCPS_ENABLED=0`, etc.). Filters to first-party weekly-pool models only. | Three concrete gaps: (1) `_default_config_path()` relies on `GROK_HOME`, while Canopy isolates `grok 1.0.116` through `HOME`; (2) `_read_byok_models()` fails with `key_override_unknown` if the user's personal `~/.grok/config.toml` exists (solved by isolated `HOME`); (3) `_authenticate_cached_token()` (`:1244`) checks for `"cached_token"`, whereas `grok 1.0.116` ACP `initialize` advertises `"grok.com"` and `"xai.api_key"`. |
| Claude adapter vs. external agent | `brain/src/canopy_brain/subscription_claude.py` & `brain/src/canopy_brain/external_claude.py` | `subscription_claude.py` fails closed with `unsupported` because a signed-in restricted turn is unverified. `external_claude.py` implements the separate opt-in local external-agent flow where unmodified `claude` + `claude-agent-acp` calls `CanopyMCPServer` over `goals.sock`. | Keep handoff separate from the planner. |
| Discovery & reply checks | `brain/src/canopy_brain/connections.py` & `brain/src/canopy_brain/connection_reply.py` | Passive discovery inspects binaries only (`consent_required` before network); active check queries at most one user-approved company; reply check sends one context-free `"Reply with exactly CANOPY."` turn; both shield `adapter.aclose()` against `SIGTERM`. | Both gate on `subscription.plan_isolation_verified(route_id) is True` — currently missing on `main`, blocking all connected plans. |
| Router, Stop & audit | `brain/src/canopy_brain/providers.py`, `brain/src/canopy_brain/server.py`, `brain/src/canopy_brain/recovery.py` | `validate_subscription_chain()` forbids mixing subscriptions with API keys. `_subscription_snapshot()` captures `(observation_id, capture_generation, capture_held, scope_id, scope_revoked, observation_invalidated, stopped, active_app, mode)` and aborts before `before_prompt()` if state changed during discovery. Task-local failover advances only on `quota_exhausted` before any output tokens. | `SubscriptionPlannerAdapter.plan()` opens a fresh adapter subprocess per turn (maximizing turn isolation; measure cold-start latency before considering warm per-task workers). |

### 2.2 Existing Swift Client, Keychain & UI Stack

| Component | Path | Observed Behavior at `774dbbcc` | Gaps / Issues Found |
| --- | --- | --- | --- |
| Keychain store | `Sources/CanopyBrainClient/KeychainStore.swift` | Stores Canopy's own API keys (`com.canopy.brain.apikeys`) and app notes (`com.canopy.app-notes`) in macOS **legacy login keychain** with `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` (not Data Protection Keychain). Uses `LAContext` (`interactionNotAllowed = true`) for non-blocking presence checks (`containsAccount`). | Cleanly scoped to Canopy's own secrets; never reads or writes vendor subscription Keychain items (`Codex Auth`, Antigravity keyring, etc.). |
| Brain process manager | `Sources/CanopyBrainClient/BrainProcessManager.swift` | Passes `--subscription-allow-cloud`, `--subscription-allow-fallback`, `--subscription-provider-billing`. Uses allowlisted env in `PlannerProviderUtility.helperEnvironment` (`HOME`, `PATH`, `USER`, `LOGNAME`, `TMPDIR`, `LANG`, `LC_ALL`, `XDG_CONFIG_HOME`). | **Security gap in `BrainProcessManager.start()` (`:657-677`):** copies full `ProcessInfo.processInfo.environment` and injects all `knownKeyEnvVars` from Keychain whenever `approvedHostedModel == nil` — which includes subscription routes! Must switch to an allowlisted env and omit all Keychain API keys when running a subscription route. |
| Provider utility & discovery | `Sources/CanopyBrainClient/PlannerModels.swift`, `Sources/CanopyBrainClient/ModelConnection/ModelConnectionService.swift` | Spawns `-m canopy_brain.cli subscription <status\|models\|login>` with `stdin=null`, `stderr=null`, 300s login timeout; `ModelConnectionService.run()` adds `SIGTERM` + 2s `SIGKILL` escalation. | `PlannerProviderUtility.run()` discards `stderr` (`FileHandle.nullDevice`) and closes `stdin`, hiding device-code prompts or sanitized diagnostic codes during interactive login flows. |
| Settings & Onboarding UI | `Sources/Canopy/Settings/ModelConnections.swift`, `Sources/Canopy/PlannerModelCatalog.swift`, `Sources/Canopy/PlannerModelPicker.swift`, `Sources/Canopy/Session/LiveSessionController+ModelChoice.swift` | Explicit company disclosure sheet before online check or `Use`; separate confirmation dialog for `provider-managed billing`; `removePlan(_:)` triggers `emergencyStop` if running and forgets the model in Preferences. | **Route-ID drift:** `Preferences.swift:91`, `PlannerModelCatalog.swift:25`, `PanelSessionFacts.swift:95`, `MenuBarRecipientDisclosure.swift:275`, and `CanopyDiagnostics.swift:465` recognize `"codex-acp"` only, while `ModelAccountCheck.codex`, `connections.py`, and `connection_reply.py` emit `"codex-app-server"`. Also `removePlan(_:)` needs separate **Disconnect** vs. **Sign out** actions (with a shared-keyring warning for Antigravity). |
| Data removal | `Sources/Canopy/AppBasics/DataRemovalService.swift` | Safe `openat`/`O_NOFOLLOW`/`fstat` ownership-verified deletion for history, notes, and API keys. | Needs a dedicated removal path for Canopy-managed isolated provider directories (`Canopy/Codex/`, `Canopy/Grok/`, and `Canopy/Antigravity/` config/agent dirs) with `O_NOFOLLOW` guarantees. |

---

## 3. How ADEs Handle BYO Subscriptions on macOS

Modern Agent Development Environments (ADEs) — notably **Orchestrator (`orchestrator.inc`)** and **T3 Code (`pingdotgg/t3code`)** — solve macOS subscription integration by treating the vendor's official CLI binary as the **sole authentication and protocol boundary**. Understanding what works in ADEs — and where Canopy must go further — is the foundation of this architecture.

### 3.1 Orchestrator (`orchestrator.inc`) Pattern

Orchestrator supervises parallel fleets of coding agents (Codex, Claude Code, Antigravity, etc.) across isolated git worktrees using user-owned vendor subscriptions rather than resold API keys:

1. **Native CLI Auth Delegation:** Orchestrator never implements vendor OAuth clients or scrapes browser cookies. It delegates sign-in to each vendor's official CLI login command (`codex login`, `claude auth login`, `agy login`) and relies on the CLI's native token refresh.
2. **Per-Account Isolated Directories:** To support multiple accounts per vendor and prevent session/state collisions, Orchestrator provisions a dedicated per-account directory on disk (owner-only permissions) and binds each spawned agent session to its account directory using vendor-specific environment variables (`CODEX_HOME`, `CLAUDE_CONFIG_DIR`) or CLI flags (`--app-data-dir`, `--gemini-dir`) rather than mutating global `~/.codex` or overriding `HOME`.
3. **Multi-Account Switching & Quota Pooling:** Because each account lives in its own isolated directory, switching accounts or load-balancing across a subscription pool is a clean env/flag swap at session launch, avoiding token clobbering or cross-account refresh-token races.
4. **ACP & Harness Lifecycle:** Orchestrator communicates with agents over structured bidirectional transports (Agent Client Protocol — ACP — or `codex app-server` JSON-RPC over stdio), supervising process liveness, propagating cancellation, and cleaning up child processes when a session ends.
5. **OS Keychain Interaction:** When vendor CLIs run natively on macOS, they may consult the user's login Keychain (`~/Library/Keychains/login.keychain-db`). Keeping real `HOME` intact allows native Keychain lookups when required, while choosing file-backed storage inside isolated per-account directories (where the vendor supports it) prevents Keychain slot collisions and multi-account overwrites.

### 3.2 T3 Code (`pingdotgg/t3code`) Pattern

T3 Code is an open-source multi-provider desktop/web control plane for Codex and Claude Code:

1. **Native CLI Sign-In:** Users authenticate via the vendor CLI (`codex login`, `claude auth login`) directly; T3 Code never handles passwords, OAuth client secrets, or raw bearer tokens.
2. **`codex app-server` JSON-RPC over stdio:** T3 Code spawns `codex app-server` and communicates via newline-delimited JSON-RPC over `stdin`/`stdout` to drive turns, stream typed items, and observe account/rate-limit state — the exact transport Canopy adopted in `subscription_codex.py`.
3. **Shadow Homes (`CODEX_HOME`, `CLAUDE_CONFIG_DIR`) vs. Overriding `HOME`:**
   - **Never override `HOME` on macOS when a CLI uses macOS Keychain.** On macOS, `Security.framework`, `securityd`, and `CFPreferences` resolve the default user keychain path via `$HOME/Library/Keychains/login.keychain-db`. Replacing `HOME` with a synthetic directory that lacks `Library/Keychains/` causes `SecurityAgent` (`loginKC.bundle`) to pop up `"A keychain cannot be found to store “%1.”"` (the exact failure observed on Canopy's `agy_profile.py` — see §6.1) or fail with `errSecNoSuchKeychain` / `errSecAuthFailed` / `errSecInteractionNotAllowed`.
   - Instead, T3 Code uses vendor-specific home variables:
     - **`CODEX_HOME`**: redirects Codex config (`config.toml`), caches, threads, and file-backed `auth.json` while leaving macOS `HOME` untouched.
     - **`CLAUDE_CONFIG_DIR`**: redirects Claude Code's config directory (on macOS, Claude Code keys its Keychain item to `CLAUDE_CONFIG_DIR`, so changing it targets a distinct Keychain slot).
   - **Sole exception where overriding `HOME` is valid:** A CLI verified to store credentials strictly in files under `$HOME` with **zero** macOS Keychain storage and **no** vendor-specific home env var — exactly the verified case for `grok 1.0.116` (see §5.3).
4. **Concurrent Refresh-Token Race Warning:** Sharing one `CODEX_HOME` or Keychain slot across concurrent CLI/ADE processes that independently refresh OAuth tokens causes refresh-token invalidation races (`invalid_grant` / dropped logins). Isolating homes and serializing refreshes prevents this.

### 3.3 Codex CLI Credential Store Internals (`openai/codex`)

Understanding `codex-rs`'s credential store (`codex-keyring-store` / `keyring_store.rs`) explains why PR #153's file-backed design is completely immune to macOS Keychain failures:

1. **`cli_auth_credentials_store` in `$CODEX_HOME/config.toml`:**
   - **`"file"`**: Persists credentials as JSON in `$CODEX_HOME/auth.json` with owner-only permissions (`chmod 0600`). Performs **zero** OS Keychain / `SecurityServer` IPC.
   - **`"keyring"`**: Stores credentials strictly in the OS native keyring (macOS Keychain, Windows Credential Manager, Linux Secret Service via D-Bus); never writes `auth.json`.
   - **`"auto"`**: Attempts OS keyring first and falls back to `auth.json` only when keyring is deemed unavailable. *(Gotcha: macOS Keychain permission/ACL/sandbox errors often surface as fatal platform storage errors rather than triggering silent fallback to `file`.)*
   - **`"ephemeral"`**: Holds tokens strictly in process memory; lost on process exit.
   - *(Note: MCP OAuth tokens have a separate setting, `mcp_oauth_credentials_store`, irrelevant to Canopy because Canopy forces `mcp_servers={}`.)*

2. **macOS Keychain Addressing Scheme (when `keyring` or `auto` is used):**
   - **Service name:** `"Codex Auth"`
   - **Account key:** `"cli|<sha256(canonical_CODEX_HOME)>"` (derived from the SHA-256 hash of the canonicalized `CODEX_HOME` path).
   - **Path-canonicalization pitfall:** On macOS, `/var` -> `/private/var` and `/tmp` -> `/private/tmp`; any symlink mismatch hashes to a different Keychain slot and appears signed out.

3. **Why Ad-Hoc Signed, Non-TTY, or Sandboxed Apps Hit macOS Keychain Failures:**
   - **Overridden `HOME`:** Redirecting `HOME` removes `$HOME/Library/Keychains/login.keychain-db`, triggering `SecurityAgent` (`loginKC.bundle`) `"A keychain cannot be found to store “%1.”"`.
   - **Seatbelt (`sandbox-exec`) Mach IPC or `/usr/bin/security` denial:** Under `(deny default)`, blocking `com.apple.SecurityServer` / `com.apple.securityd` (or blocking `process-exec` of `/usr/bin/security` for `go-keyring` CLIs) causes `Platform secure storage failure: UNIX[Operation not permitted]` or keyring lookup failure.
   - **Non-interactive / detached subprocess (`CSSMERR_CSP_NO_USER_INTERACTION` / `errSecInteractionNotAllowed` `-25308`):** Subprocesses spawned with piped `stdin`/`stdout`/`stderr` and no controlling TTY cannot display Keychain ACL prompts and immediately return `-25308` or `-25293`.
   - **Ad-hoc signing & code-signature ACL drift (`-34018` / `errSecAuthFailed`):** Classic login Keychain items bind their ACL to the creating binary's Designated Requirement (DR) / CDHash; ad-hoc rebuilds (`codesign -s -`) change CDHash on every build.

### 3.4 ADE vs. Canopy Comparison

| Dimension | Orchestrator (`orchestrator.inc`) | T3 Code (`pingdotgg/t3code`) | Canopy BYOS (Target Design) |
| --- | --- | --- | --- |
| Primary purpose | Supervise fleet of autonomous coding agents | Unified GUI control plane for coding agents | Safe macOS desktop computer-use planner |
| Agent tool access | **Wanted** (shell, file edit, git, MCP) | **Wanted** (shell, file edit, git, MCP) | **Strictly forbidden** in planner mode (plain-text Canopy commands only) |
| OS sandboxing of CLI | Optional / workspace-scoped | Delegated to vendor CLI sandbox | **Mandatory** macOS `sandbox-exec` `(deny default)` on discovery & inference |
| Provider home strategy | Isolated per-account dirs + native env vars/flags | Shared `~/.codex` (or shadow `CODEX_HOME`/`CLAUDE_CONFIG_DIR`) | **Provider-matched Canopy isolation:** Codex via `CODEX_HOME`, Antigravity via `--gemini-dir` + `--app-data-dir` (real `HOME`), Grok via isolated `HOME` + `--no-leader`/`--leader-socket` |
| Credential storage | Native CLI (isolated file or Keychain) | Native CLI (Keychain or `auth.json`) | **Codex & Grok:** isolated file-backed (`0700`/`0600`), zero Keychain. **Antigravity (`agy 1.6.2`):** native macOS Keychain (`zalando/go-keyring`) with real `HOME` + scoped Phase B access |
| Multi-account pooling | First-class (`ao account switch`, quota pooling) | Single active CLI login per shadow home | Single user-chosen account per provider (extensible to multi-profile dirs for Codex/Grok via same layout) |
| Billing safety | User manages account pools | User manages CLI accounts | **Fail-closed:** strips API keys, verifies included quota, blocks unverified overages unless explicit `provider-managed billing` opt-in |
| Claude subscription | Supported inside unmodified user-operated `claude` | Supported via local `claude` CLI | **Built-in planner:** API key only (`claude-code` fail-closed). **External agent:** opt-in local unmodified `claude` calling Canopy MCP (`external_claude.py`) |

---

## 4. Canopy's Requirements Beyond a Coding ADE

A coding ADE wants the underlying CLI to inspect repositories, execute tests, and call MCP tools. Canopy's built-in planner has the **opposite trust model**: Canopy feeds potentially hostile screen content (AX labels, browser text, cropped window screenshots) into the model and expects **only** typed Canopy command proposals, which Canopy's native Swift authority (`DesktopActionExecutor`) independently validates, reviews, and executes.

If a prompt injection on a web page causes a BYOS CLI subprocess to run a shell command, read `~/.ssh/id_ed25519`, curl an attacker URL, or invoke a user's personal MCP server, Canopy's entire desktop safety boundary collapses.

### 4.1 Four-Layer Strict Tool Lockdown

Canopy must never rely on a single defense. A subscription route may return `plan_isolation_verified(route_id) == True` **only** when all four layers are active and verified by automated negative tests:

1. **Layer 1 — Provider-Native Tool Stripping (Pre-Prompt):**
   - **Codex:** Launch `codex app-server --listen stdio://` with Canopy's clean `$CODEX_HOME/config.toml` plus explicit CLI overrides: `cli_auth_credentials_store="file"`, `model_provider="openai"`, `mcp_servers={}`, `web_search="disabled"`, `features.shell_tool=false`, `features.view_image=false`, `features.hooks=false`, `features.multi_agent=false`, `features.memories=false`, `sandbox="read-only"`, `ephemeral=true`.
   - **Antigravity (`agy 1.6.2`):** Launch with `--gemini-dir <Canopy/Antigravity/gemini>`, `--app-data-dir app-data`, `--include-default-customizations=false`, `--disable-telemetry`, and Canopy's custom agent definition setting `excludeDefaultComponents: true` and `tools: []` (offline verification on `agy 1.6.2` proved this strips **all 14 actionable built-in tools** in both `agy acp` and `agy -p`), plus `mcpServers: []`.
   - **Grok Build (`grok 1.0.116`):** Launch with isolated `HOME=~/Library/Application Support/Canopy/Grok/home` (containing **no** user `config.toml`, plugins, or MCP configs), `--no-leader` (or isolated `--leader-socket` inside the ephemeral turn dir), Canopy's 19 `_ISOLATION_ENV_OVERRIDES` (`GROK_SANDBOX=strict`, `GROK_SANDBOX_AUTO_ALLOW_BASH=0`, `GROK_WRITE_FILE=0`, `GROK_WEB_FETCH=0`, `GROK_SUBAGENTS=0`, `GROK_LSP_TOOLS=0`, `GROK_MEMORY=0`, `GROK_*_MCPS_ENABLED=0`, `GROK_*_HOOKS_ENABLED=0`), and `mcpServers: []`.
2. **Layer 2 — Protocol Capability Denial & Fail-Fast Abort:**
   - Advertise `clientCapabilities: {fs: {readTextFile: false, writeTextFile: false}, terminal: false}` on ACP `initialize`.
   - Pass `mcpServers: []` on every `session/new` and `mcp_servers={}` on every `thread/start`.
   - Reject *every* server->client approval or tool request (`session/request_permission`, `fs/*`, `terminal/*`, Codex approval RPCs), immediately send `session/cancel` / `turn/interrupt`, mark the turn violated, and discard all output.
   - Abort immediately on any forbidden item notification (`tool_call`, `tool_call_update`, `FORBIDDEN_CODEX_ITEM_TYPES`).
3. **Layer 3 — OS Kernel Confinement (`sandbox-exec` Deny-Default):**
   - Wrap every Phase B discovery and inference subprocess in `/usr/bin/sandbox-exec -f <profile.sb>` with `(version 1) (deny default)` (see §4.2).
   - Even if a vendor CLI update silently adds a new built-in tool or ignores a config flag, the macOS kernel blocks reading user files (`~/Desktop`, `~/Documents`, `~/.ssh`, `~/.aws`), writing outside the allowed mutable dirs, executing shells (`/bin/sh`), accessing the clipboard/AX/WindowServer, or connecting to `goals.sock`.
4. **Layer 4 — Planner Output Verification & Native Authority:**
   - Validate returned text with `_check_no_nested_tool_line()`, reject non-text / refusal / interrupted turns, pin exact model confirmation (`thread_resp["model"] == model` or ACP `session/set_config_option`), and pass only the first parsed Canopy command to Canopy's native policy + review + single-use dispatch permit boundary.

### 4.2 macOS `sandbox-exec` × Keychain vs. File-Backed Credential Architecture

#### 4.2.1 Baseline Seatbelt Profile (Phase B: Codex & Grok — Zero Keychain)

For **Codex** (`cli_auth_credentials_store = "file"`) and **Grok 1.0.116** (`~/.grok/` file-backed, `security-framework` TLS cert trust only), Phase B requires **zero** Keychain access and **zero** `/usr/bin/security` execution:

```scheme
(version 1)
(deny default)

;; Process lifecycle — allow ONLY the resolved vendor binary (and pinned runtime if needed; NEVER /bin/sh or /usr/bin/security)
(allow process-fork)
(allow process-exec
    (literal "<RESOLVED_VENDOR_BINARY>")
)
(allow signal (target self))

;; System runtime libraries, dyld shared cache, CA certificates & DNS/TLS metadata (read-only)
(allow file-read-metadata)
(allow file-read*
    (subpath "/usr/lib")
    (subpath "/usr/share")
    (subpath "/System/Library")
    (subpath "/Library/Preferences/com.apple.security.plist")
    (literal "/etc/hosts")
    (literal "/etc/resolv.conf")
    (literal "/private/etc/hosts")
    (literal "/private/etc/resolv.conf")
    (literal "/private/etc/ssl/cert.pem")
    (subpath "/private/etc/ssl/certs")
    (literal "/dev/null")
    (literal "/dev/urandom")
    (literal "/dev/random")
    (subpath "<VENDOR_BINARY_INSTALL_PREFIX>")
)
(allow file-write* (literal "/dev/null"))

;; Strictly scoped mutable state: ONLY this provider's Canopy-isolated home + this turn's 0700 tempdir
(allow file-read* file-write*
    (subpath "<CANOPY_PROVIDER_HOME>")           ;; Codex/home/.codex OR Grok/home/.grok
    (subpath "<EPHEMERAL_TURN_TEMPDIR>")         ;; 0700 tempdir holding optional frame_0.jpg & sockets/tmp
)

;; Minimal Mach lookups for DNS & TLS certificate trust ONLY — EXPLICITLY NO SecurityServer, WindowServer, AX, Pasteboard
(allow sysctl-read)
(allow mach-lookup
    (global-name "com.apple.system.opendirectoryd.libinfo")
    (global-name "com.apple.mDNSResponder")
    (global-name "com.apple.SystemConfiguration.configd")
    (global-name "com.apple.trustd.agent")       ;; Satisfies Grok's security-framework TLS cert trust without Keychain
)

;; Outbound HTTPS/TLS only (no inbound listeners, no arbitrary Unix sockets, no Canopy goals.sock)
(allow network-outbound
    (remote tcp "*:443")
    (literal "/private/var/run/mDNSResponder")
)
```

> [!IMPORTANT]
> **Baseline Sandbox Invariants (Codex & Grok):**
> 1. **Zero access to `goals.sock`:** Prevents a compromised planner from calling Canopy's own MCP tools in a loop.
> 2. **Zero access to `com.apple.SecurityServer`, `/usr/bin/security`, or `~/Library/Keychains`:** Codex uses `cli_auth_credentials_store="file"`; Grok uses `~/.grok/` files + `com.apple.trustd.agent` for TLS trust only.
> 3. **Zero access to user data:** `~/Desktop`, `~/Documents`, `~/Downloads`, `~/.ssh`, `~/.aws`, personal `~/.codex`, personal `~/.grok`, `~/.claude`, and `~/.gemini` are all denied by default.
> 4. **Write access inside `<CANOPY_PROVIDER_HOME>` is required for token refresh:** OAuth refresh tokens rotate atomically onto `auth.json`, serialized by Canopy's per-provider `flock`.
> 5. **Canonicalize every path with `os.path.realpath()`:** macOS `/var` -> `/private/var` symlinks otherwise cause spurious Seatbelt denials.

#### 4.2.2 Deep Trade-Off Analysis: Antigravity (`agy 1.6.2`) `/usr/bin/security` & `go-keyring` in Phase B

Verified findings from `canopy-148` establish that `agy 1.6.2` stores OAuth credentials on macOS via **`zalando/go-keyring`**, whose `macOSXKeychain` backend executes `/usr/bin/security` as a child process against `$HOME/Library/Keychains/login.keychain-db` (with a file fallback when the OS keyring is unavailable). Blocking `(allow process-exec (literal "/usr/bin/security"))` in Phase B blocks `go-keyring`'s Keychain lookup.

There are three architectural options for `agy 1.6.2` on macOS:

| Option | Design | Security Impact | Functional & UX Impact | Verdict |
| --- | --- | --- | --- | --- |
| **Option A (Recommended for `agy 1.6.2`)** | **ADE-aligned real `HOME` + native flags (`--gemini-dir`, `--app-data-dir`, `--include-default-customizations=false`) + narrowly scoped `agy`-only Phase B Keychain profile.** Allow `(process-exec (literal "/usr/bin/security"))`, `(mach-lookup "com.apple.SecurityServer" "com.apple.securityd")`, and `(file-read* file-write* (subpath "<REAL_HOME>/Library/Keychains"))` **ONLY** in `agy`'s Phase B Seatbelt profile (never Codex or Grok). | **Explicitly bounded residual risk:**<br>• `/usr/bin/security` is a general Keychain CLI, so in theory a compromised `agy` binary could query other Keychain items whose ACL explicitly trusts `/usr/bin/security` (such as other CLI tools' `go-keyring` entries).<br>• **Mitigations holding in depth:** (1) Layer 1 (`excludeDefaultComponents: true` + `tools: []`) strips all 14 built-in tools so prompt injection cannot invoke shell/CLI commands — only `agy`'s unmodified Go runtime invokes `go-keyring` with hardcoded Antigravity service/account arguments; (2) Layer 2 aborts on any ACP tool/permission request; (3) Layer 3 still denies `/bin/sh`, all user files (`~/Desktop`, `~/Documents`, `~/.ssh`, `~/.aws`, `~/.codex`, `~/.grok`), and `goals.sock`; (4) Canopy's own Keychain items (`com.canopy.brain.apikeys`, `com.canopy.app-notes`) are created by `Canopy.app` via `SecItemAdd` and **not** ACL-granted to `/usr/bin/security` (verified via Phase 3 negative test). | **Works cleanly today:** Zero `loginKC` alerts; seamless silent sharing with the user's existing Antigravity App/IDE/CLI sign-in (no redundant double-login); automatic OAuth token refresh works reliably across Phase A & Phase B; clean config/agent/MCP isolation via `--gemini-dir` & `--app-data-dir`. | **ADOPT for `agy 1.6.2`** (with explicit Phase 3 Keychain ACL negative test + upgrade trigger to Option C if upstream `agy` adds an explicit file-store flag) |
| **Option B** | Block `/usr/bin/security` in Phase B and hope `go-keyring` falls back to file storage while Phase A runs unsandboxed | Strongest sandbox if it worked — **but broken by design** | **Split-brain auth failure:** Unsandboxed Phase A `agy login` succeeds against `/usr/bin/security` and writes tokens to `login.keychain-db`; sandboxed Phase B blocks `/usr/bin/security`, falls back to an **empty** file store, and permanently reports `auth_required`! Even attempting to block `/usr/bin/security` in Phase A breaks compatibility with users already signed in via Antigravity App/IDE and relies on undocumented error-handling behavior in `go-keyring`. | **Reject** |
| **Option C (Future Hardening Target)** | Explicit vendor-supported file-backed store inside `--app-data-dir` (equivalent to Codex's `cli_auth_credentials_store = "file"`), removing `/usr/bin/security` and `SecurityServer` from `agy`'s Phase B sandbox | **Gold standard:** Matches Codex and Grok's zero-Keychain Phase B Seatbelt profile and isolates Canopy logout from Antigravity App/IDE | Not currently exposed as an explicit documented flag in `agy 1.6.2` (file fallback triggers only on keyring error, not via opt-in config). | **Track upstream** — adopt immediately if `agy` adds an explicit file-backed store setting |

> [!WARNING]
> **Critical Constraint on Option A (`agy`-only exception):** The `(process-exec (literal "/usr/bin/security"))` + `SecurityServer` + `~/Library/Keychains` Seatbelt rules MUST live in an isolated, explicitly audited `allow_agy_keyring=True` branch of the SBPL generator used **exclusively** by `subscription_antigravity.py`. `subscription_codex.py` and `subscription_grok.py` MUST assert `allow_agy_keyring=False` and run automated negative tests proving `/usr/bin/security` and `SecurityServer` are kernel-denied (`EPERM`).

*(Note on `sandbox-exec` longevity: Apple marks `sandbox-exec` deprecated for Mac App Store apps, though it remains kernel-enforced and widely used by Developer ID macOS developer tools including Codex itself. Canopy pairs `sandbox-exec` with a startup/CI self-test verifying kernel `EPERM` on a sentinel file outside allowed paths; if a future macOS release ever removes `sandbox-exec`, `plan_isolation_verified()` fails closed immediately rather than silently running unsandboxed.)*

### 4.3 Directory Layout & File Permissions

Aligned with PR #153's `codex_profile.py` layout (which uses `~/Library/Application Support/Canopy Plan Test/Codex/home/.codex/` in the test bundle and `~/Library/Application Support/Canopy/<Provider>/` in the main app):

```text
~/Library/Application Support/Canopy/                 (app support root; test build uses "Canopy Plan Test")
├── Codex/                                            (mode 0700, owner-verified, O_NOFOLLOW)
│   ├── .lock                                         (flock exclusive lock for auth/refresh/turns)
│   └── home/.codex/                                  (CODEX_HOME, mode 0700; real HOME preserved)
│       ├── config.toml                               (Canopy-written: cli_auth_credentials_store="file", mcp_servers={}, web_search="disabled", ...)
│       └── auth.json                                 (written ONLY by unmodified `codex`, mode 0600, NEVER read by Canopy)
├── Antigravity/                                      (mode 0700, owner-verified, O_NOFOLLOW; real HOME ALWAYS preserved)
│   ├── .lock                                         (flock exclusive lock)
│   ├── gemini/                                       (--gemini-dir: isolated settings.json, custom agent manifest with excludeDefaultComponents:true + tools:[], zero user MCPs)
│       └── app-data/                                 (--app-data-dir app-data, relative to gemini/: isolated logs, caches, work state; NO Keychain override)
└── Grok/                                             (mode 0700, owner-verified, O_NOFOLLOW)
    ├── .lock                                         (flock exclusive lock)
    └── home/                                         (HOME for grok 1.0.116 ONLY — safe because grok uses file-backed ~/.grok/ & TLS-only security-framework)
        └── .grok/                                    (written ONLY by unmodified `grok`, mode 0700; auth files 0600; ZERO user config.toml/plugins)
```

Before every launch, Canopy validates directory ownership (`st_uid == geteuid()`), non-symlink ancestry (`O_NOFOLLOW`), and `0700` permissions (matching the rigor in `Sources/Canopy/AppBasics/DataRemovalService.swift`).

### 4.4 Secret Hygiene, Consent, Quota/Stop Races, Logout, Refresh & ToS

#### Secret Hygiene
- **Zero credential custody:** Canopy never opens, parses, hashes, logs, or copies `auth.json` or OS Keychain vendor items. Canopy learns auth status solely from the vendor CLI's official status/RPC response (`account/read`, `agy login --status`, ACP `authenticate(methodId="grok.com")`).
- **Environment scrubbing (fix required in `BrainProcessManager.start()`):**
  - When the active planner route is a subscription route, `BrainProcessManager.start()` (`:657-677`) must switch from copying `ProcessInfo.processInfo.environment` to an explicit allowlist and must **not** inject `OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, `GEMINI_API_KEY`, `OPENROUTER_API_KEY`, or `CANOPY_DEXTER_KEY` into `canopy-brain`.
  - Each Python adapter additionally strips its provider's API-key / base-URL / cloud-billing env vars before spawning the vendor CLI (defense in depth).
- **Redacted errors & diagnostics:** `SubscriptionError.detail` never includes raw CLI stdout/stderr, JSON-RPC error strings, URLs with query tokens, or paths under `$HOME`. `CanopyDiagnostics` exports only status codes and route IDs.

#### User Consent & Billing Boundaries
- **Passive discovery is 100% offline:** Opening Onboarding or Settings checks only whether `codex`, `agy`, or `grok` is installed on disk (`not_installed` vs. `consent_required`). Zero packets leave the Mac until the user clicks "Check sign-in" or "Sign in" for one named company.
- **Explicit company & billing disclosure:** Before `Use`, Canopy names the exact recipient company (OpenAI, Google, or xAI) and states whether included quota is verified (`no_paid_fallback == True`) or whether the user must opt into `provider-managed billing` (e.g., Codex App Server does not report whether automatic credit reload is disabled in ChatGPT settings).
- **No silent cross-billing fallback:** `validate_subscription_chain()` in `providers.py` forbids mixing subscription routes with metered API keys. Task-local failover (`subscription_allow_fallback`) may only move to another explicitly configured subscription or local model, and **only** on verified `quota_exhausted` before any output tokens were streamed.
- **Window sharing & App Notes isolation:** `_notes_company` in `ModelRouter` ties a task that consumed user App Notes to that single company (or `THIS_MAC`), blocking failover to a second company mid-task.

#### Quota, Stop, and Subprocess Races
- **Discovery-to-Prompt TOCTOU protection:** CLI discovery (`discover()`) can take 1–5 seconds. Canopy captures `_subscription_snapshot()` before calling `adapter.plan()` and rechecks it inside `before_prompt()` right before transmitting the prompt (`providers.py:1373`). If the user hits Stop, takes over the mouse/keyboard, holds capture, revokes window scope, or switches apps during discovery, `before_prompt()` raises `EgressViolation` and **zero prompt bytes are sent**.
- **Orphan subprocess reaping:** Every adapter must launch its child in its own process group (`start_new_session=True` + `os.killpg` on cancel/timeout), shield `adapter.aclose()` from `CancelledError`, and honor the `SIGTERM` -> 2s -> `SIGKILL` escalation path (`ModelConnectionService.swift:158`, `connections.py:187`).
- **Warm vs. cold subprocess lifecycle:** Phase 1–2 retain per-turn ephemeral sessions inside a fresh `0700` turn tempdir for maximum isolation; evaluate persistent per-task sandboxed workers only after measuring real p50/p95 startup latency (strictly tearing down on Stop, idle timeout, or model switch).
- **Quota & refresh serialization:** Canopy's single-writer desktop lease ensures only one live task runs at a time; pairing it with the per-provider `flock` guarantees Settings refresh / reply checks cannot race a live planner turn for quota or token refresh.

#### Local Sign-Out vs. Remote Revocation (Provider-Specific Semantics)

Today, clicking **Remove** in Settings (`ModelConnections.removePlan`) only stops the active task and clears `preferredPlannerModel` in `Preferences`. Target lifecycle distinguishes **Disconnect** vs. **Sign out** vs. **Revoke everywhere**, accounting for `agy`'s shared macOS Keychain:

| Action | Codex & Grok (Fully Isolated Canopy Credentials) | Antigravity (`agy 1.6.2` — Shared macOS Login Keychain) |
| --- | --- | --- |
| **Disconnect in Canopy** | `emergencyStop` if active; clear `preferredPlannerModel` & `subscriptionAllowCloud`; detach brain helper. Credentials stay in `Canopy/Codex/` or `Canopy/Grok/`. Personal `~/.codex` / `~/.grok` untouched. | `emergencyStop` if active; clear `preferredPlannerModel` & `subscriptionAllowCloud`; wipe Canopy's `Canopy/Antigravity/{gemini,app-data}` config/logs; **does NOT run `agy logout`**, leaving the user's standalone Antigravity App/IDE/CLI signed in. |
| **Sign out of `<Provider>`** *(Local Logout)* | Stop active task & acquire `.lock` -> run `codex logout` (with Canopy `CODEX_HOME`) or `grok logout` (with Canopy `HOME`) -> safely unlink `Canopy/Codex/` or `Canopy/Grok/` with `O_NOFOLLOW` -> clear Preferences. **Personal `~/.codex` / `~/.grok` untouched.** | Behind an explicit confirmation dialog warning: *"Signing out of Antigravity also signs out the Antigravity app, IDE, and CLI on this Mac"* -> stop active task & acquire `.lock` -> run `agy logout` (real `HOME`) -> safely unlink `Canopy/Antigravity/` with `O_NOFOLLOW` -> clear Preferences. |
| **Revoke everywhere** *(Remote Logout)* | Direct link to provider account security dashboard (`chatgpt.com/#settings/Security`, `accounts.x.ai`) to revoke refresh tokens server-side. | Direct link to `myaccount.google.com/security` to revoke Google OAuth tokens server-side. |

#### Token Expiry & Refresh Lifecycle
1. **In-place rotation:** Vendor CLIs automatically refresh short-lived access tokens and atomically update `auth.json` (Codex/Grok) or the login Keychain entry (`agy` via `/usr/bin/security`).
2. **Serialization via `.lock`:** Exclusive `flock` on `Canopy/<Provider>/.lock` across login, discovery, reply check, and inference turns prevents concurrent refresh-token invalidation (`invalid_grant`).
3. **Expiry & revocation handling:** Refresh failures (`401`, `invalid_grant`, `token_revoked`) normalize cleanly to `SubscriptionError("auth_required", ...)` — never retrying in a tight loop and never falling back to a metered API key. The UI transitions to `.signedOut` with a one-click **Sign in** button.

#### Provider Terms of Service Matrix

| Provider | Governing Policy / Terms | Permitted BYOS Pattern in Canopy | Prohibited Pattern |
| --- | --- | --- | --- |
| **OpenAI (Codex / ChatGPT)** | [Codex Auth](https://developers.openai.com/codex/auth), [Codex App Server](https://developers.openai.com/codex/app-server), [Unlocking the Codex Harness](https://openai.com/index/unlocking-the-codex-harness/) | Driving unmodified user-installed `codex app-server` using ChatGPT sign-in (`account/login/start` / `codex login`) for the user's own session; no API-key masquerading. | Extracting ChatGPT OAuth tokens to call OpenAI endpoints directly; reselling or pooling subscriptions across users. |
| **Google (Antigravity / `agy`)** | `antigravity.google/terms` (cl. 6), [Antigravity ACP docs](https://antigravity.google/docs/ide/extensions/acp), [Custom Agents docs](https://antigravity.google/docs/cli/reference) | **Reported verified:** `antigravity.google/terms` cl. 6 permits running unmodified `agy` + custom agent (`excludeDefaultComponents: true`, `tools: []`) + Canopy MCP / ACP on the user's own subscription. | Bypassing the `agy` runtime, extracting personal Google OAuth tokens, or wrapping `agy` as a raw multi-tenant proxy. |
| **xAI (Grok Build / `grok`)** | [Grok Build Docs](https://docs.grok.com/build/overview), [Models & Pricing](https://docs.grok.com/build/agents-window/models-and-pricing) | Driving unmodified user-installed `grok` CLI via documented `grok login --oauth` / `--device-auth` and ACP `grok.com` auth strictly on included first-party models. | Reading `~/.grok/` credential tokens directly; routing third-party prepaid-credit models under included-plan claims. |
| **Anthropic (Claude)** | [Claude Code Legal & Compliance](https://code.claude.com/docs/en/legal-and-compliance#authentication-and-credential-use), [Agent SDK Overview](https://platform.claude.com/docs/en/agent-sdk/overview) | **Built-in planner:** `anthropic-api` with user's Claude Console API key in macOS Keychain. **External agent:** opt-in local unmodified `claude` + `claude-agent-acp` calling Canopy MCP (commercial distribution of consumer-plan integration requires an Anthropic commercial agreement). | Offering `claude.ai` OAuth sign-in or routing Canopy's built-in planner through Free/Pro/Max subscription credentials. |

---

## 5. Provider-by-Provider Design Matrix and Lifecycles

### 5.1 Unified Provider Design Matrix

| Dimension | Codex (`codex-app-server`) | Antigravity (`antigravity-acp`, `agy 1.6.2`) | Grok Build (`grok-acp`, `grok 1.0.116`) | Claude (`claude-code` / `anthropic-api`) |
| --- | --- | --- | --- | --- |
| **Status in BYOS** | **Phase 1** (Draft PR #153) | **Phase 2** (Draft PR #155 / Issue #122) | **Phase 2** (Draft PR #155 / Issue #122) | **Fail-closed for BYOS planner** (`anthropic-api` API key only; opt-in external MCP agent separate) |
| **Binary** | `codex` (user-installed) | `agy` (`>= 1.6.2`, user-installed) | `grok` (`>= 1.0.116`, user-installed) | `claude` (external MCP only; never invoked by BYOS planner) |
| **Isolation Mechanism** | `CODEX_HOME=<realpath(Canopy/Codex/home/.codex)>` (**real `HOME` preserved**) | `--gemini-dir <Canopy/Antigravity/gemini>` + `--app-data-dir app-data` + `--include-default-customizations=false` (**real `HOME` preserved — NEVER override `HOME`**) | `HOME=<realpath(Canopy/Grok/home)>` + `--no-leader` (or `--leader-socket <turn_dir>/leader.sock`) *(not `GROK_HOME`; safe because Grok uses zero Keychain storage)* | macOS Keychain (`com.canopy.brain.apikeys` / `ANTHROPIC_API_KEY`) for API route only |
| **Phase A Login (Interactive, Unsandboxed)** | `codex app-server` `account/login/start` (`type="chatgpt"` or `"chatgptDeviceCode"`) or `codex login` | `agy login` (browser OAuth: personal Google, Workspace PAYG, Enterprise/SSO), `agy login --no-browser`, or `agy acp --login` (real `HOME`; only the `acp` form accepts `--gemini-dir` / `--app-data-dir`) | `grok login --oauth` (browser loopback) or `grok login --device-auth` / `--device-code` (with isolated `HOME`) | Refused (`unsupported`) |
| **Credential Storage** | `$CODEX_HOME/auth.json` (`0600`) forced via `cli_auth_credentials_store = "file"` (`subscription_codex.py:608,738`) | **macOS login Keychain via `zalando/go-keyring`** (`/usr/bin/security` -> `login.keychain-db`), with file fallback; shared silently with Antigravity App/IDE/CLI | **File-backed under `$HOME/.grok/`** (`0700`/`0600`). Uses macOS `security-framework` **only** for TLS cert trust, NOT Keychain storage | Legacy login Keychain (`KeychainStore.swift`) for `ANTHROPIC_API_KEY` |
| **Non-Interactive Auth Check** | `codex app-server` -> `account/read` (`account.type == "chatgpt"`; rejects `apiKey`) | `agy login --status` (exit `0`/`1`) + ACP `initialize` (`authMethods`: `oauth-personal` only; reject `gemini-api-key` and `agent-platform`) + `settings.json` (`modelProvider != "gemini"`) | ACP `initialize` on `grok agent --no-leader stdio` (`authMethods`: **`grok.com`** only; strictly reject **`xai.api_key`**) | Returns `unsupported` offline |
| **Quota & Overage Verification** | `account/rateLimits/read` -> `usedPercent < 100`, `spendControlReached != true`. Auto-reload is not exposed -> `no_paid_fallback=False`, `provider_managed_eligible=True` (requires user consent) | `agy usage --json` + `settings.json` (`useG1Credits=false`, no GCP project, no PAYG) -> `no_paid_fallback=True` when explicitly proved off, else `provider_managed_eligible` | `grok usage --json` (fail-closed `no_paid_fallback=True` only when overage/auto-top-up explicitly off); first-party weekly-pool models only | Metered API budget cap enforced by `BudgetGuard` |
| **Inference Transport** | `codex app-server --listen stdio://` (JSON-RPC NDJSON, ephemeral `thread/start` + `turn/start`) | `agy acp --stdio --disable-telemetry --include-default-customizations=false --gemini-dir ... --app-data-dir ...` (ACP v1, fresh `session/new` per turn) | `grok agent --no-leader stdio` (ACP v1, fresh `session/new` per turn) | Direct HTTPS `api.anthropic.com/v1/messages` |
| **Layer 1 Tool Lockdown** | `config.toml` + `-c` flags: `mcp_servers={}`, `web_search="disabled"`, `features.shell_tool=false`, `features.view_image=false`, `features.hooks=false`, `features.multi_agent=false`, `features.memories=false`, `sandbox="read-only"` | **Verified on `agy 1.6.2`:** custom agent in `--gemini-dir` with `excludeDefaultComponents: true` + `tools: []` strips **all 14 actionable built-in tools** in both `agy acp` and `agy -p`; `mcpServers: []` | Isolated `HOME` (zero personal `config.toml`/plugins/MCPs) + 19 `GROK_*=0` env overrides + `mcpServers: []` | No tools declared in API payload |
| **Layer 3 OS Sandbox (Phase B)** | `sandbox-exec` `(deny default)`: **zero** `SecurityServer`, **zero** `/usr/bin/security`, **zero** `Keychains`; R/W only `Canopy/Codex/home/.codex` + `<TURN_DIR>`; HTTPS `:443` | `sandbox-exec` `(deny default)`: **verified holds on `agy 1.6.2`**; R/W `Canopy/Antigravity/{gemini,app-data}` + `<TURN_DIR>`; narrowly scoped `agy`-only exception for `/usr/bin/security` + `SecurityServer` + `~/Library/Keychains` (§4.2.2) | `sandbox-exec` `(deny default)`: **zero** `SecurityServer`, **zero** `/usr/bin/security`, **zero** `Keychains`; `com.apple.trustd.agent` for TLS trust; R/W only `Canopy/Grok/home/.grok` + `<TURN_DIR>`; HTTPS `:443` | N/A (direct HTTPS via `EgressPolicy`) |
| **Model Pinning** | Exact match on `thread_resp["model"] == model` | ACP `session/set_config_option` confirmed via `AcpModelSelection.confirmed_by()`; router/auto aliases excluded | ACP `session/set_config_option` confirmed; router & third-party prepaid models excluded | Exact model field verified in JSON response |
| **Image Input** | `localImage` pointing to `0600` PNG/JPEG in ephemeral `0700` `<TURN_DIR>` | Base64 ACP `image` content block (only when `promptCapabilities.image == true`) | Base64 ACP `image` content block (only when `promptCapabilities.image == true`) | Base64 image block (when window sharing on) |
| **Local Logout** | `codex logout` (Canopy `CODEX_HOME`) + wipe `Canopy/Codex/` (personal `~/.codex` untouched) | **Disconnect** wipes `Canopy/Antigravity/` only; **Sign out** warns user that `agy logout` also signs out Antigravity App/IDE/CLI on this Mac | `grok logout` (Canopy `HOME`) + wipe `Canopy/Grok/` (personal `~/.grok` untouched) | Delete `ANTHROPIC_API_KEY` from Keychain (`DataRemovalService`) |

### 5.2 Antigravity (`agy 1.6.2`) Verified Implementation Notes

Verified offline on `agy 1.6.2` (`canopy-148`):
- **Login & auth methods:** Supports `agy login` (browser OAuth for personal Google, Workspace PAYG, Gemini Enterprise/SSO), `agy login --no-browser` (URL + paste code), `agy login --status` (exit `0`/`1`), `agy acp --login` (ACP terminal auth), and `agy logout`. ACP `initialize` advertises three `authMethods`: `oauth-personal` (accepted for subscription mode), `gemini-api-key` (requires `modelProvider="gemini"` in `settings.json` + `GEMINI_API_KEY` — **must reject**), and `agent-platform` (GCP ADC — **must reject**).
- **Native isolation without overriding `HOME`:** Pass `--gemini-dir <Canopy/Antigravity/gemini>`, `--app-data-dir app-data`, and `--include-default-customizations=false` on `agy acp` while preserving the user's real `HOME`. In `agy 1.6.2` no other command accepts these flags: `login`, `logout`, `login --status` and `usage` reject them, so they run without this isolation. `--app-data-dir` must be a name relative to `--gemini-dir`; an absolute path makes `session/new` fail. This isolates `settings.json`, custom agents, MCP configs, logs, and work state completely without breaking `Security.framework`'s `login.keychain-db` lookup.
- **Tool stripping verified:** A Canopy custom agent manifest inside `--gemini-dir` with `excludeDefaultComponents: true` and `tools: []` strips **all 14 actionable built-in tools** in both `agy acp` and `agy -p`.
- **OS sandbox & terms verified:** `sandbox-exec` `(deny default)` holds cleanly with the narrowly scoped `agy`-only `/usr/bin/security` + `SecurityServer` rule (§4.2.2), and `antigravity.google/terms` clause 6 permits unmodified `agy` + custom agent + Canopy MCP/ACP on the user's own subscription.

### 5.3 Grok Build (`grok 1.0.116`) Verified Implementation Notes

Verified offline on `grok 1.0.116` (`canopy-148`):
- **Login & ACP auth methods:** Supports `grok login` (`--oauth` browser loopback and `--device-auth` / `--device-code`) and `grok logout`. ACP (`grok agent --no-leader stdio`) advertises `authMethods`: **`grok.com`** (subscription OAuth — **accept**) and **`xai.api_key`** (`XAI_API_KEY` or `config.toml` — **must reject**).
  - **Required code fix vs. `main`:** `brain/src/canopy_brain/subscription_grok.py:1244` currently looks for `"cached_token"` in `authMethods` and references the `GROK_HOME` env var (`:256`). Update to authenticate via `grok.com` (refusing `xai.api_key`) and isolate via `HOME`.
- **File-backed storage & safe `HOME` isolation:** `grok 1.0.116`'s bundled docs list a `GROK_HOME` env var, but Canopy isolates with `HOME` and never passes `GROK_HOME` on; all config, sessions, plugins, and cached credentials live under `~/.grok/` resolved via `HOME`. Because `grok` uses macOS `security-framework` **only** for TLS certificate trust (`com.apple.trustd.agent`) and **never** for Keychain credential storage, setting `HOME=<realpath(Canopy/Grok/home)>` + `--no-leader` (or `--leader-socket` inside `<TURN_DIR>`) completely isolates Canopy's Grok profile, eliminates `key_override_unknown` caused by users' personal `~/.grok/config.toml`, and keeps Phase B 100% free of `SecurityServer` and `/usr/bin/security`.

### 5.4 Architecture & Lifecycle Diagrams

#### Figure 1 — BYOS Trust Boundary & Provider-Matched Isolation Architecture

```mermaid
flowchart TD
    subgraph Swift["Canopy.app (Swift Native Trust Boundary)"]
        UI["Settings / Onboarding / Consent Sheet"]
        Owner["Session Owner + DesktopActionExecutor (Sole Mac Writer)"]
        KC["macOS Login Keychain (Canopy API Keys & App Notes ONLY)"]
        BPM["BrainProcessManager (Allowlisted Env; NO API Keys in BYOS Mode)"]
    end

    subgraph Python["canopy-brain (Loopback Python Planner)"]
        Router["ModelRouter + _subscription_snapshot() + Stop Guard"]
        Gate["plan_isolation_verified() + Per-Provider flock"]
        Adapters["SubscriptionAdapter (Codex / Antigravity / Grok)"]
    end

    subgraph PhaseA["Phase A · Interactive Login (User-Triggered, Unsandboxed)"]
        LoginCLI["Unmodified Vendor CLI (codex / agy / grok login)"]
        Browser["User Default Browser + 127.0.0.1 OAuth Callback"]
        LoginCLI <--> Browser
    end

    subgraph IsoDirs["~/Library/Application Support/Canopy/<Provider>/ (0700)"]
        CodexDir["Codex/home/.codex/ (CODEX_HOME, file auth.json 0600)"]
        AgyDir["Antigravity/{gemini,app-data}/ (--gemini-dir/--app-data-dir, real HOME)"]
        GrokDir["Grok/home/.grok/ (isolated HOME, file creds 0600, --no-leader)"]
    end

    subgraph PhaseB["Phase B · macOS sandbox-exec (deny default)"]
        RunCG["Codex & Grok CLI (ZERO SecurityServer, ZERO /usr/bin/security)"]
        RunAgy["Antigravity agy 1.6.2 (tools:[] + scoped /usr/bin/security ONLY)"]
        TurnDir["Ephemeral Turn Tempdir (0700, optional frame_0.jpg)"]
        Denied["DENIED FOR ALL: /bin/sh, ~/.ssh, User Files, goals.sock"]
    end

    UI -->|Explicit company consent| BPM
    BPM --> Router
    Router --> Gate
    Gate --> Adapters
    Adapters -->|Phase A: Login| LoginCLI
    LoginCLI -->|Codex / Grok| CodexDir
    LoginCLI -->|Grok| GrokDir
    LoginCLI -->|agy go-keyring via real HOME| UserKC["User login.keychain-db (Antigravity shared keyring)"]
    Adapters -->|Phase B: Acquire lock + Spawn| RunCG
    Adapters -->|Phase B: Acquire lock + Spawn| RunAgy
    RunCG <--> CodexDir
    RunCG <--> GrokDir
    RunCG <--> TurnDir
    RunAgy <--> AgyDir
    RunAgy <-->|Scoped go-keyring| UserKC
    RunAgy <--> TurnDir
    RunCG -.->|Kernel EPERM| Denied
    RunAgy -.->|Kernel EPERM| Denied
    RunCG -->|HTTPS :443| Cloud["Vendor Cloud (OpenAI / Google / xAI)"]
    RunAgy -->|HTTPS :443| Cloud
    RunCG -->|Plain-text Canopy command| Router
    RunAgy -->|Plain-text Canopy command| Router
    Router -->|Proposal only| Owner
```

#### Figure 2 — Sign-In, Sandboxed Discovery/Turn, Refresh & Stop Race Sequence

```mermaid
sequenceDiagram
    participant U as User / Swift UI
    participant B as canopy-brain Router
    participant L as Provider .lock (flock)
    participant A as Phase A Login CLI
    participant S as Phase B sandbox-exec CLI
    participant V as Vendor Cloud (HTTPS :443)

    Note over U,B: Passive discovery checks binary presence only (0 network calls)

    U->>B: Click "Sign in" for chosen provider (explicit company consent)
    B->>L: Acquire exclusive flock on Canopy/<Provider>/.lock
    B->>B: Prepare isolated provider dir (Codex: CODEX_HOME+file; agy: --gemini-dir/--app-data-dir + real HOME; Grok: isolated HOME)
    B->>A: Spawn unmodified CLI unsandboxed for browser OAuth
    A->>U: Open validated HTTPS authUrl in user's browser
    U->>V: Complete sign-in -> localhost callback
    A->>A: Store tokens natively (Codex/Grok: 0600 file; agy: login.keychain-db via real HOME)
    A-->>B: Login completed
    B->>L: Release flock

    Note over U,B: Live Planner Turn (Phase B — Strict Seatbelt Confinement)
    U->>B: Submit goal (observation snapshot S0)
    B->>L: Acquire exclusive flock (serializes OAuth refresh)
    B->>S: Spawn sandbox-exec(deny default) vendor CLI (Codex/Grok: NO Keychain; agy: scoped keyring)
    S->>V: Check account/rateLimits/models (rotates token atomically if needed)
    V-->>S: Subscription verified, included quota > 0, exact model pinned
    B->>B: before_prompt(): verify _subscription_snapshot() == S0 (Stop / takeover / hold race guard)
    alt Snapshot changed or Stop fired during discovery
        B->>S: Kill process group immediately (0 prompt bytes sent)
        B->>L: Release flock
    else Snapshot still valid
        B->>S: Send prompt + optional 0600 frame in ephemeral 0700 tempdir
        S->>V: Inference request (built-in tools stripped)
        alt CLI requests any tool/approval/forbidden item
            B->>S: Reject + cancel/interrupt + abort turn
        else Clean text completion
            V-->>S: Plain-text Canopy command
            S-->>B: Verified text response
            B->>S: Close & reap subprocess + delete ephemeral tempdir
            B->>L: Release flock
            B-->>U: Propose 1 command to Swift DesktopActionExecutor
        end
    end
```

---

## 6. Root Cause: Live macOS Keychain Sign-In Error (`SecurityAgent` / `loginKC.bundle`)

### 6.1 Verified Root Cause (`canopy-123` Disk & Code Forensics — Reported)

Disk and source forensics by `canopy-123`, corroborated by `canopy-148`'s `agy 1.6.2` verification, pinpointed the **exact** alert, mechanism, and file/line origin — clearing Draft PR #153 (Codex) and directly validating the ADE macOS isolation invariant:

| Forensic Field | Verified Finding |
| --- | --- |
| **Exact macOS alert** | `SecurityAgent` (`loginKC.bundle/.../loginKCLocalizable.loctable`): **`"A keychain cannot be found to store “%1.”"`** — a native macOS `Security.framework` / `loginKC` dialog, **not** a Canopy error string and **not** an ad-hoc code-signing entitlement error. |
| **Actual triggering code** | `canopy-148` Antigravity (`agy`) login in the main Canopy app — **NOT** Draft PR #153 Codex (`Canopy Plan Test.app` was never launched: neither `~/Library/Application Support/Canopy Plan Test` nor `dev.canopy.planTest.Canopy.plist` existed, whereas `~/Library/Application Support/Canopy/Antigravity` was modified at **10:35 IST**, matching the user's report). |
| **Exact files & lines** | 1) `canopy-148/brain/src/canopy_brain/agy_profile.py:217-261` overrides `HOME=~/Library/Application Support/Canopy/Antigravity/home` and wipes all non-`.gemini` directories, leaving **no `$HOME/Library/Keychains/`**.<br>2) `canopy-148/brain/src/canopy_brain/agy_bridge.py:400-406` runs `agy login` unsandboxed with that overridden `HOME` (`agy_profile.py:90` also permits `com.apple.SecurityServer`). |
| **Exact failure mechanism** | Post-OAuth, `agy 1.6.2` uses `zalando/go-keyring` (`macOSXKeychain` -> `/usr/bin/security`) to write its credential to the macOS login keychain. `Security.framework` resolves `$HOME/Library/Keychains/login.keychain-db` inside the overridden `HOME` (`.../Canopy/Antigravity/home/Library/Keychains/`), finds no keychain directory or DB there, and triggers macOS `SecurityAgent` (`loginKC.bundle`) to pop up `"A keychain cannot be found to store “%1.”"`. |
| **Why PR #153 Codex is unaffected** | PR #153 explicitly forces `cli_auth_credentials_store = "file"` (`subscription_codex.py:608,738`), stores `auth.json` under `~/Library/Application Support/Canopy Plan Test/Codex/home/.codex/` (`0o700`, `codex_profile.py`), and denies `com.apple.SecurityServer` in `_SANDBOX` (`subscription_codex.py:617-635`). Codex never calls macOS Keychain. |
| **Canopy's own `KeychainStore.swift`** | Uses the **legacy login keychain** strictly for Canopy's own API keys (`com.canopy.brain.apikeys`) and app notes (`com.canopy.app-notes`), not Apple's Data Protection Keychain — unrelated to the `loginKC` alert. |

### 6.2 Why This Directly Validates the ADE Rule (and Secondary Keychain Risks)

This failure proves the Orchestrator / T3 Code macOS rule (§3.2): **NEVER override `HOME` on macOS when a child CLI uses macOS Keychain.** Even when `SecurityServer` Mach lookup is allowed (`agy_profile.py:90`), replacing `HOME` breaks `$HOME/Library/Keychains/login.keychain-db` lookup inside `Security.framework`.

Because `agy 1.6.2` natively provides `--gemini-dir`, `--app-data-dir`, and `--include-default-customizations=false`, overriding `HOME` was completely unnecessary. Removing the `HOME` override in `agy_profile.py` fixes the `loginKC` alert at the root while keeping full config/agent/MCP isolation.

*(Note: When `agy` runs under Phase B `sandbox-exec`, Canopy must also keep real `HOME` intact and apply §4.2.2's `agy`-only `/usr/bin/security` + `SecurityServer` rule, while keeping Codex and Grok 100% Keychain-free so secondary non-TTY `-25308` and ad-hoc CDHash ACL risks can never affect them.)*

---

## 7. Phased Implementation and Verification Plan

This plan sequences changes cleanly across the shared foundation, Draft PR #153 (Codex), and Draft PR #155 / Issue #122 (`agy 1.6.2` & `grok 1.0.116`).

### Phase 0 — Shared BYOS Isolation Foundation (Python + Swift)

1. **Unify route IDs (fix observed drift):**
   - Canonicalize Codex subscription route ID to `codex-app-server` while accepting `codex-acp` uniformly across `Preferences.swift:91`, `PlannerModelCatalog.swift:25`, `PanelSessionFacts.swift:95`, `MenuBarRecipientDisclosure.swift:275`, and `CanopyDiagnostics.swift:465`.
2. **Create `brain/src/canopy_brain/subscription_isolation.py`:**
   - Generalize PR #153's `codex_profile.py` directory-hygiene checks into a shared provider profile manager under `~/Library/Application Support/Canopy/<Provider>/` (`0700`, `O_NOFOLLOW` + `st_uid == geteuid()`, canonicalized via `os.path.realpath()`).
   - Add per-provider exclusive `flock` (`Canopy/<Provider>/.lock`) with bounded acquisition timeout.
   - Centralize macOS `sandbox-exec` SBPL generation with explicit `allow_agy_keyring: bool = False` (default `False`; permitted only for `antigravity-acp`) plus a startup self-test proving `sandbox-exec` returns `EPERM` on a sentinel file outside allowed paths.
   - Implement `plan_isolation_verified(route_id)` in `subscription.py`, returning `True` only when (a) Layer 1 tool stripping, (b) isolated provider profile, and (c) `sandbox-exec` self-test are all active on this host.
3. **Tighten Swift child-process & logout hygiene:**
   - Update `BrainProcessManager.start()` (`:657-677`) to use an allowlisted environment and omit all Keychain API keys (`OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, `GEMINI_API_KEY`, `OPENROUTER_API_KEY`, `CANOPY_DEXTER_KEY`) whenever a subscription route is active.
   - Extend `DataRemovalService.swift` + Settings `removePlan` to separate **Disconnect** vs. **Sign out** (with the explicit shared-keyring warning dialog for Antigravity, and `O_NOFOLLOW` wipe of `Canopy/<Provider>/`).
   - Preserve sanitized login error reporting in `PlannerProviderUtility.run()` without breaking stdout JSON framing.

**Implementation notes (Phase 0 as built):**

- **The gate is a check, not a flag.** `plan_isolation_verified(route_id, binary=None)` calls the adapter's own `verify_isolation(binary) -> bool` and then the sandbox self-test. A provider without that hook stays off. No provider defines it in Phase 0.
- **The §4.2.1 profile needed `(import "dyld-support.sb")` and `file-map-executable`.** Without them no process starts on macOS 27.3, so a self-test that only looks for a failure would pass for the wrong reason. The self-test therefore also requires an allowed read to succeed.
- **The install prefix is not readable by default.** Only the CLI file itself is; an adapter lists more with `extra_read_subpaths`. Loopback is closed unless an adapter names a port.
- **The lock survives a wipe.** Python and Swift take the same `.lock`, delete it last, and check that a lock they win is still the file at that path.
- **Sign out reports what happened.** An adapter's `logout(env=...)` runs the vendor's command. For Antigravity, Canopy says it signed out only if that command confirmed it.
- **The Keychain test never asks `/usr/bin/security` to open a Canopy key,** because macOS would show a dialog. It checks that the item's access list does not include the tool, and separately that macOS refuses a program missing from such a list.

### Phase 1 — Draft PR #153 Codex Hardening & Merge Readiness

1. **Preserve PR #153's verified Keychain-free Codex design (`canopy-123`):**
   - Retain `cli_auth_credentials_store = "file"` (`subscription_codex.py:608,738`), `codex_profile.py`'s `0o700` isolated `Codex/home/.codex/` directory, and `_SANDBOX` denying `SecurityServer` (`:617-635`) and `/usr/bin/security`.
2. **Wire PR #153 onto Phase 0 primitives:**
   - Add per-provider `flock` on `Codex/.lock`, canonicalize `CODEX_HOME` with `os.path.realpath()`, preserve real `HOME`, keep Phase A login outside `_SANDBOX` and Phase B inside `_SANDBOX`, and implement `codex logout` + `O_NOFOLLOW` wipe.
3. **Apply Swift route-ID & env-scrubbing fixes** so `codex-app-server` works end-to-end across Onboarding, Settings, MenuBar disclosure, and Diagnostics.
4. **Enable `plan_isolation_verified("codex-app-server")` / `"codex-acp"`** once Phase 3 Codex tests pass.

### Phase 2 — Draft PR #155 / Issue #122: Antigravity (`agy 1.6.2`) & Grok Build (`grok 1.0.116`)

Unblocks paused Draft PR #155 with exact verified fixes:

1. **Antigravity (`agy_profile.py`, `agy_bridge.py`, `subscription_antigravity.py`):**
   - **Remove `HOME` override & directory wipe in `agy_profile.py:217-261`:** Always preserve the user's real `HOME` so `Security.framework` finds `~/Library/Keychains/login.keychain-db` cleanly (fixing the `"A keychain cannot be found to store “%1.”"` alert).
   - **Switch isolation to native `agy 1.6.2` flags:** Pass `--gemini-dir <realpath(Canopy/Antigravity/gemini)>`, `--app-data-dir app-data`, and `--include-default-customizations=false` on `agy acp` only. `agy login`, `agy logout`, `agy login --status` and `agy usage --json` reject these flags and run with the real `HOME` alone. `agy usage --json` also needs the user's own `~/.gemini`, so Canopy runs that one command outside `sandbox-exec`, as it does for login and logout. Every command that carries a request stays inside.
   - **Install Canopy custom agent in `--gemini-dir`:** Write `excludeDefaultComponents: true` + `tools: []` custom agent manifest (verified to strip all 14 actionable built-in tools in `agy 1.6.2`) and reject `gemini-api-key` and `agent-platform` ACP `authMethods` (accept `oauth-personal` only).
   - **Apply `agy`-only Phase B Seatbelt profile:** Use `allow_agy_keyring=True` (scoped `/usr/bin/security` + `SecurityServer` + `~/Library/Keychains`, keeping `/bin/sh`, all user files, `~/.ssh`, `~/.codex`, `~/.grok`, and `goals.sock` denied) + per-provider `flock`.
   - **Implement safe Disconnect vs. Sign Out UX:** Disconnect wipes `Canopy/Antigravity/{gemini,app-data}` without calling `agy logout`; explicit Sign Out shows the shared-keyring warning before calling `agy logout`.
2. **Grok Build (`subscription_grok.py`):**
   - **Replace `GROK_HOME` with isolated `HOME`:** Set `HOME=<realpath(Canopy/Grok/home)>` (safe because `grok 1.0.116` is file-backed under `~/.grok/` and uses `security-framework` for TLS cert trust only) and pass `--no-leader` (or `--leader-socket <turn_dir>/leader.sock`). This eliminates `key_override_unknown` for users with a personal `~/.grok/config.toml`.
   - **Fix ACP `authMethods` check (`subscription_grok.py:1244`):** Authenticate strictly via **`grok.com`** (replacing stale `cached_token`) and explicitly reject **`xai.api_key`**.
   - **Apply zero-Keychain Phase B Seatbelt profile:** `allow_agy_keyring=False` (denies `SecurityServer`, `/usr/bin/security`, and `~/Library/Keychains`; permits `com.apple.trustd.agent` for TLS trust + R/W on `Canopy/Grok/home/.grok` and `<TURN_DIR>`) + per-provider `flock`.
   - **Verify Layer 1 tool stripping** on `grok 1.0.116` before setting `plan_isolation_verified("grok-acp") = True`.
3. **Update `docs/privacy.md`** after live verification to accurately describe each enabled connected plan's exact destination, sent data, and isolation boundary.

### Phase 3 — Automated Offline & macOS Sandbox Verification Suite

All checks below run offline with **zero real accounts or cloud calls**:

| Test Category | Target Suite | Required Assertion |
| --- | --- | --- |
| **Codex & Grok Seatbelt negative escape tests (macOS)** | `brain/tests/test_subscription_sandbox.py` (new) | Spawn a probe inside the `allow_agy_keyring=False` `sandbox-exec` profile and assert kernel `EPERM` on: (1) reading sentinel files in real `$HOME`, `~/.ssh`, `~/.codex`, `~/.grok`, `~/Desktop`; (2) writing outside `<CANOPY_PROVIDER_HOME>` and `<TURN_DIR>`; (3) connecting to `goals.sock`; (4) executing `/usr/bin/security` and querying `com.apple.SecurityServer`; (5) executing `/bin/sh` or unauthorized binaries; (6) binding a TCP listener. |
| **Antigravity (`agy`) Seatbelt & Keychain ACL tests (macOS)** | `brain/tests/test_subscription_sandbox.py` | Spawn a probe inside the `allow_agy_keyring=True` profile and assert: (1) real `$HOME` files (`~/.ssh`, `~/Desktop`, `~/.codex`, `~/.grok`, `goals.sock`, `/bin/sh`) are still kernel-denied (`EPERM`); (2) writing outside `Canopy/Antigravity/{gemini,app-data}` and `<TURN_DIR>` (other than `Keychains`) is denied; (3) `/usr/bin/security find-generic-password -s com.canopy.brain.apikeys` cannot silently extract a Canopy-created Keychain test secret (ACL isolation verified). |
| **Tool lockdown & protocol violation tests** | `test_subscription_codex.py`, `test_subscription_antigravity.py`, `test_subscription_grok.py` | Verify Layer 1 flags/manifests (`cli_auth_credentials_store="file"`, `excludeDefaultComponents: true` + `tools: []`, `GROK_*=0` + `--no-leader`, `grok.com` auth rejecting `xai.api_key`, `oauth-personal` rejecting `gemini-api-key`/`agent-platform`); verify any `tool_call`, `FORBIDDEN_CODEX_ITEM_TYPES`, `session/request_permission`, `fs/*`, or `terminal/*` aborts immediately with zero output accepted. |
| **Credential & env hygiene tests** | `test_subscription_runtime.py`, Swift `BrainProcessManagerTests` | Assert `0700`/`0600` checks, `O_NOFOLLOW` symlink refusal, real `HOME` preserved for Codex & `agy`, isolated `HOME` for Grok, all API-key env vars stripped in both `BrainProcessManager.start()` and Python adapters, and zero tokens in `SubscriptionError` or `CanopyDiagnostics`. |
| **Stop, capture-hold & refresh-lock races** | `test_subscription_runtime.py` | 100× randomized race injecting Stop / takeover / capture-hold during `discover()` -> assert `before_prompt()` aborts with 0 prompts sent and 0 orphan subprocesses remaining. Concurrent discovery + turn on same provider -> serialized cleanly by `.lock`. |
| **Route-ID consistency & removal tests** | Swift `PlannerModelCatalogTests`, `SettingsViewTests`, `AppBasicsTests` | Verify `codex-app-server` resolves company, disclosure sheet, diagnostics, and Preferences consistently; verify Codex/Grok Sign Out wipes only `Canopy/<Provider>/`; verify Antigravity Disconnect does NOT invoke `agy logout`. |

### Phase 4 — Manual Human-Gated Live Verification Checklist

Executed manually on a real Mac (both ad-hoc local dev build and Developer ID signed build) only after Phases 0–3 are green:

- [ ] **Codex (`Canopy Plan Test.app` & main `Canopy.app`, ad-hoc + Developer ID):** Confirm `~/Library/Application Support/Canopy Plan Test/Codex/home/.codex/` (or `Canopy/Codex/home/.codex/`) is created; fresh sign-in succeeds with **zero** macOS Keychain prompts or `loginKC` alerts; personal `~/.codex/auth.json` is untouched; Canopy `auth.json` is mode `0600`.
- [ ] **Codex inference & lockdown:** `CANOPY` reply check passes; live desktop task succeeds; adversarial prompt asking Codex to run `ls ~` or read `~/.ssh` produces zero tool execution and fails closed if attempted.
- [ ] **Codex logout & re-login:** "Sign out of Codex" removes `Canopy/Codex/`, UI returns to `signed_out`, personal `codex` CLI outside Canopy remains logged in; re-login works cleanly.
- [ ] **Antigravity (`agy >= 1.6.2`):** Fresh `agy login` via Canopy succeeds with **zero** `SecurityAgent` (`"A keychain cannot be found to store"`) alerts; `agy login --status`, `agy usage --json`, `CANOPY` reply check, and live turn pass under `sandbox-exec`, with `--gemini-dir` / `--app-data-dir` / `--include-default-customizations=false` on `agy acp` and `excludeDefaultComponents: true` + `tools: []`; zero built-in tools callable.
- [ ] **Antigravity Disconnect vs. Sign Out:** Disconnect wipes `Canopy/Antigravity/` and leaves standalone `agy` / Antigravity IDE signed in; explicit Sign Out shows the shared-keyring warning dialog before running `agy logout`.
- [ ] **Grok Build (`grok >= 1.0.116`):** Works even when the user has an existing personal `~/.grok/config.toml` (no `key_override_unknown`); ACP authenticates via `grok.com` (never `xai.api_key`); third-party prepaid models excluded; `CANOPY` reply check and live turn pass under zero-Keychain `sandbox-exec`; personal `~/.grok/` untouched on login and logout.
- [ ] **Claude compliance check:** Claude Code subscription remains visibly unavailable (`unsupported`) for Canopy's built-in planner with guidance to use `anthropic-api` or opt-in external MCP.
- [ ] **Stop mid-discovery:** Clicking Stop while Codex, `agy`, or `grok` is in `discover()` cancels immediately and leaves zero orphan `codex`, `agy`, or `grok` processes in `ps`.

## Personal Claude Code SDK mode (API billing)

In a personal **Debug** build, open Settings → Models. Save your own Anthropic Console key, choose Sonnet 5.6 and complete the ordinary paid API reply check. Remove any backup. Select **Use SDK until disconnected** in Local agent session. This selection persists on this Mac. It authorizes billable API requests through local Claude Code. It does not use a Claude subscription. “Selected” records your choice only. Runtime checks happen at each planning step.

Use the normal composer or microphone. Local shortcuts still run locally. Planner steps use a fresh Claude Agent SDK session. The usual task view shows results, approvals and receipts. Stop cancels pending work. **Disconnect** ends the selection and deselects Sonnet without deleting the key or changing native Claude sign-in. To return to the direct API, choose the model again explicitly. Check the app and receipt before resubmitting an interrupted action.

This narrow qualification requires macOS build 26C62, the tested unmodified Claude Code 2.1.358 binary, Node (tested 26.15.1 at /opt/homebrew/bin/node, also checks /usr/local/bin/node), and a user-installed claude-agent-acp with its nested @anthropic-ai/claude-agent-sdk 0.3.232. Canopy checks the CLI and SDK hashes and imports the SDK directly. No package is installed by Canopy. Missing or changed dependencies, a system ClaudeCode management directory, unexpected tool or billing reports, and failed key checks block the turn. Check these prerequisites or disconnect. Release builds cannot launch SDK mode, including with the separate handoff flag.

The trusted local Node host starts the CLI under the shared deny-default Seatbelt profile. Only the CLI gets a writable temporary profile, no personal workspace or Keychain access, and the scoped loopback MCP endpoint. The CLI receives an explicit API key in the child environment. It can reach HTTPS in production. Built-in tools, hooks, slash commands, setting sources and session persistence are disabled. The only MCP tool stages a command. A single-turn limit ends inference after the tool result. Canopy accepts that specific limit event only after matching the proposal, session, model, first-party usage and key source. The normal task loop parses and checks the command, owns approvals and signed execution, and handles uncertain effects. No automatic switch to another transport occurs.

Run `PYTHONPATH=brain/src python3 -m unittest brain.tests.test_claude_session` on a qualified Mac. Tests use disposable profiles, a synthetic API key, loopback-only CLI networking, fake speech and a simulated desktop. Check for skips. Real account access, billing, managed-device behavior and live desktop operation remain unverified. No commercial permission is assumed. [Authentication and credential use](https://code.claude.com/docs/en/legal-and-compliance#authentication-and-credential-use) distinguishes end-user sign-in to unmodified Claude Code from product credential routing. The [Agent SDK overview](https://code.claude.com/docs/en/agent-sdk/overview) directs third-party products to API authentication absent approval. Native plan routing remains disabled.

## Claude Code offline qualification

Run `PYTHONPATH=brain/src python3 -m unittest brain.tests.test_claude_tool_bridge brain.tests.test_external_claude`. The binary tests skip unless the exact tested Claude Code 2.1.358 and macOS 26C62 builds are installed. Check for skips before interpreting the result.

The test uses Claude Code’s native print stream directly, with a disposable home, a synthetic key and network access only to a fake provider and Canopy’s MCP server on loopback. It uses the shared task lifecycle, including Stop. The provider requests all four Canopy callbacks and eight unavailable tools. The action callback returns a refusal. No desktop action runs. The test checks the provider tool list, rejected calls, CLI startup reports, seeded customizations and Stop during a pending response. Separate fixture tests cover managed MCP denials and unreadable settings.

This does not establish a live plan route. The private profile cannot access the existing macOS Keychain sign-in. The sandbox also cannot establish the effective managed settings of a signed-in installation. Before enabling ordinary tasks, verify native plan authentication with no API-key fallback, managed restrictions including managed hooks, and the same isolated tool set together. Then verify signed permits, confirmation, Stop and receipts end to end. Do not grant access to personal configuration or import credentials to bridge the gap. The separate ACP sheet requires `claude-agent-acp` and permits Claude Code’s usual workspace tools.
