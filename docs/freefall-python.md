# Freefall Python review

Revision [9f629e4](https://github.com/walidboulanouar/freefall/tree/9f629e494186bab87a19731037c3d03981a15d91). A Python AST walk parsed every tracked Python file under `src` and `tests` without importing the project. It found 101 implementation files, 181 test files and 1,635 functions whose names start with `test_`. That last number is a definition count. Parameterization, skips and fixtures affect actual test totals. The scan did not execute Freefall. Close reading focused on the sources and tests linked below.

| Source area | Files | Functions including methods and nested definitions |
| --- | ---: | ---: |
| Top-level modules | 22 | 297 |
| act | 12 | 75 |
| audio | 8 | 81 |
| brain | 4 | 103 |
| capture | 7 | 48 |
| decide | 8 | 40 |
| live | 8 | 96 |
| mcp | 1 | 20 |
| point | 4 | 46 |
| providers | 15 | 155 |
| safety | 6 | 68 |
| server | 4 | 123 |
| tasks | 2 | 28 |

## What matters for Canopy

- [Routine recording and resolution](https://github.com/walidboulanouar/freefall/blob/9f629e4/src/freefall/tasks/routines.py#L51-L194) uses semantic labels and roles. [Replay tests](https://github.com/walidboulanouar/freefall/blob/9f629e4/tests/test_routines.py#L107-L153) change control IDs between observations and hand unfinished work to planning on a label change. Canopy compiles a reviewed sequence of intents, then looks up native controls during execution. Saved routines and model-based recovery on label changes remain open.
- [Repeat detection](https://github.com/walidboulanouar/freefall/blob/9f629e4/src/freefall/brain/loop.py#L1912-L1948) uses screen changes to distinguish progress from a loop. [Replay with missing acknowledgement](https://github.com/walidboulanouar/freefall/blob/9f629e4/tests/test_routines.py#L200-L209) stops. Canopy uses single-use action IDs within each goal and stops on uncertain delivery. A new explicitly reviewed goal has a new action scope.
- [Replanning](https://github.com/walidboulanouar/freefall/blob/9f629e4/src/freefall/brain/loop.py#L1949-L1983) considers changed image regions and Accessibility state together. [Tests](https://github.com/walidboulanouar/freefall/blob/9f629e4/tests/test_replan_ax.py#L126-L147) distinguish an animated banner from a new canvas dialog. Canopy checks task-specific evidence. It cannot yet distinguish those visual cases.
- [Safety decisions](https://github.com/walidboulanouar/freefall/blob/9f629e4/src/freefall/safety/gate.py#L1175-L1206) separate concurrent assessment from [ordered confirmation](https://github.com/walidboulanouar/freefall/blob/9f629e4/src/freefall/safety/gate.py#L1331-L1355). Canopy validates all lines before dispatch. Only a web goal immediately followed by a save can supply evidence to a file. Page text cannot introduce commands.

## Acceptance sequence

In the multiline editor review the following together. The intended result is a Calculator activation followed by a live route-specific train count in a new TextEdit draft, then a window observation.

```text
कैलकुलेटर खोलो
Find trains from Bengaluru to Mysore
Save result to TextEdit
Inspect TextEdit
```

To verify failure before any action, insert `Open Safari` between the train lookup and save. A stale web result must never be saved after the intervening goal. Check [workflow tests](../Tests/CanopyDesktopTests/WorkflowPlanTests.swift) for invalid boundaries, Hindi handoffs, maximum expanded length and context changes.

## Feature inventory of the Python runtime

This map covers the [Python tree at the reviewed revision](https://github.com/walidboulanouar/freefall/tree/9f629e494186bab87a19731037c3d03981a15d91/src/freefall). Resolve each implementation path below from `src/freefall/` and each `test_*.py` path from `tests/`. Test names identify related executable specifications in Freefall. They have not been run here. Registry entries show supported integration paths in this revision. They do not establish current cloud availability, accuracy, pricing or reliable execution in other apps.

### Follow one spoken request

Imagine asking the app to find a document and show where it appears.

1. The app can hand the session a recording, send a transcript, or stream audio to a live backend. For a discrete recording, the session checks for speech and cleans the transcript. A whole-utterance stop request cancels work before planning.
2. A short recognized command can take the instant path. A search requiring context goes to planning. The session selects a mode and target, waits for usable observations and assembles the request, relevant notes, frames and any matching control table.
3. A provider streams instructions. The parser turns each completed line into a typed command. A request to focus a search field has different checks from a request to type text into whatever currently holds focus.
4. A client-bound command receives an acknowledgement. Acknowledgement of input and observation of the result are separate. A changed result list, an unexpected dialog and an unchanged window call for different next steps.
5. The system can indicate an item with an overlay, report an answer, or continue acting within the selected mode. A replayable routine can be offered only for eligible completed work. Live speech, model use, saved routines and OS input each have separate prerequisites.

### Launch, configuration and model discovery

| User capability | Implementation and behavior | Related tests |
| --- | --- | --- |
| Launch a client or a local service | `__init__.py` exposes the package version. `__main__.py` calls `cli.py` → `main`. `build_parser` routes local runs, diagnosis, replay, models, application notes, speech model maintenance, serving, MCP, updates and benchmarks. `cmd_serve` can tie process lifetime to the client through `exit_with_app`. | `test_python_dash_m.py`, `test_cli_exact_flags.py`, `test_disconnect_cleanup.py` |
| Diagnose permissions and missing dependencies | `cli.py` → `cmd_doctor`, `_perm_checks_macos`, `_perm_checks_windows`, `doctor_fixes`, `voice_check`, `pointer_check` and `chatgpt_plan_check` distinguish host permissions, model selection, missing credentials and reachability. A successful server probe alone does not prove an app accepts input. | `test_doctor_selected_local.py`, `test_doctor_local_servers.py`, `test_doctor_ping.py` |
| Apply settings predictably | `config.py` → `load_config`, `_coerce`, `_untrusted`, `check_base_url`, `Config.api_key_source` and `Config.public_dict` handle typed settings, source trust, endpoint and key resolution, and the shareable settings view. Working-directory configuration has fewer privileges than user settings. | `test_config_validation.py`, `test_config_errors.py`, `test_config_key_map_types.py`, `test_egress_allowlist.py` |
| Show signed-in agent availability | `accounts.py` → `find`, `run_status`, `_classify_codex`, `_classify_claude` and `detect` discover installed agent CLIs and classify their status. Discovery of a Claude account is separate from the Anthropic provider's API setup. | `test_accounts.py`, `test_accounts_timeout.py` |
| Filter a provider's model list | `catalog.py` → `fetch`, `parse`, `Model.drives_freefall` and `Catalog.filtered` examine image and tool support in OpenRouter and Vercel metadata. `load` uses a 24-hour cache with stale fallback. `tested_ids` reads `tested_models.json` for benchmark labels. | `test_catalog_cache_rows.py`, `test_catalog_tested_metadata.py`, `test_catalog_writes.py` |
| Use the client OS when choosing actions | `platforms.py` → `resolve_platform` selects macOS, Windows or Linux semantics. `types.py` supplies `DisplayGeometry`, `Frame`, `Message` and `ToolSpec`. The planner host can differ from the computer that receives actions. | `test_platform.py`, `test_coordinates.py`, `test_protocol_spec.py` |

### Voice input and interruption

| Stage | Implementation and behavior | Related tests |
| --- | --- | --- |
| Acquire audio | `audio/sources.py` → `mic_chunks`, `wav_chunks`, `read_wav`, `write_wav`, `resample`. Live microphones and recordings feed a common mono PCM16 representation. File tests can exercise duration, end conditions and conversion without a microphone. | `test_audio_resample.py`, `test_wav_truncation.py`, `test_wav_write_validation.py` |
| Establish speech boundaries | `audio/vad.py` → `EnergyVAD.feed`, `_steady`, `flush` use energy, an adaptive noise floor and a silence interval. `audio/utterance.py` → `heard_speech` separately tests 30 ms windows against −55 dBFS before sending quiet push-to-talk recordings for transcription. A noisy room can exceed this threshold. | `test_vad_empty_frame.py`, `test_vad_noise_escape.py`, `test_issue264_ptt.py` |
| Reduce release latency | `audio/early.py` → `early_enabled`, `EarlyTranscriber.feed`, `take`, `cancel` allow speculative transcription in a pause. Renewed sound invalidates that result. Automatic mode restricts this optimization to local speech processing. Explicit cloud use can incur two requests for a restarted phrase. | `test_early_stt.py`, `test_voice_partial_cancel.py` |
| Choose a recognizer | `audio/stt.py` → `make_stt` routes OpenAI, Groq and compatible endpoints through `OpenAITranscription`, with separate Gemini and DeepSeek adapters. `LocalWhisper` validates a loopback service with `loopback_url`. `FakeSTT` supports deterministic input. `normalize_language` handles language hints. | `test_voice_local.py`, `test_voice_missing_key.py`, `test_voice_file_stt_errors.py` |
| Run a downloaded model | `audio/local_speech.py` → `LocalModel`, `install`, `problem`, `preload`, `LocalTranscription`. The catalog pins Parakeet v3, Canary 180M Flash and Whisper small and turbo artifacts by repository revision, size and digest. Runtime availability, language support and installed files are distinct checks. | `test_local_speech.py`, `test_canary_language.py`, `test_speech_model_storage.py` |
| Handle partial requests | `audio/voice.py` → `VoicePipeline.run`, `_addressed`, `_final`. When a decider is configured, partials ask whether speech addresses the agent and whether the instruction is complete. The smaller available probability controls early intent. Final callbacks can supply corrections. This is separate from the speculative transcription optimization. | `test_voice_e2e.py`, `test_voice_decision_errors.py`, `test_voice_partial_cancel.py` |
| Cancel by voice | `audio/utterance.py` → `clean_transcript` removes noise markers. `is_stop` compares normalized whole utterances, including Hindi forms such as “रुको” and “बंद करो”. A longer request like “stop the timer” remains a task. `server/session.py` → `Session.listen`, `drop_audio` and `stop` own session transitions. | `test_session_audio_stop.py`, `test_stale_voice.py`, `test_voice_snapshots.py` |

### Seeing the desktop and grounding references

- **Display selection.** `capture/displays.py` → `list_displays`, `cursor_position`, `display_at` and `pick_display` determine which display supplies pixels. `capture/displays_win.py` enumerates Win32 monitors. `_win32.py` → `ensure_dpi_aware` addresses display scaling. `act/mapping.py` → `Mapping.to_global`, `to_shot` and `scale_delta` handle frame versus display coordinates. See `test_windows_display.py` and `test_coordinates.py`.
- **Frame acquisition.** `capture/backends.py` → `make_backend` chooses ScreenCaptureKit or MSS depending on the platform and configuration. `SCKBackend._get_filter` builds the display filter. `capture/capturer.py` → `Capturer.capture_once` and `_run` manage periodic acquisition. `capture/gate.py` → `fit_size`, `encode_jpeg`, `ChangeGate.check` downscale, measure thumbnail changes and retain occasional heartbeats even when static. See `test_mss_capture.py`, `test_frame_counts.py` and `test_cli_capture_loss.py`.
- **Ordering and waiting.** `capture/ring.py` → `FrameRing.push` updates sequence and change count under a lock. `notify` wakes readers when metadata follows an image. `wait_for`, `wait_change_after` and `shows_after` help separate observations made before and after an action. A frame received later can still have been captured earlier. See `test_bench_speed.py`, `test_frame_notifications.py`, `test_settle_race.py` and `test_frame_wait_budget.py`.
- **Accessibility tables.** `elements.py` → `parse_table`, `ElementTable.fits`, `ElementStore.receive` and `for_frame` associate a client's numbered control list with the displayed image. The code checks geometric relevance and uses role, name and enabled state. `commands.py` → `_element_line` resolves numbered references. Revalidation at action time still depends on the native client. See `test_elements.py`, `test_element_text.py` and `test_transient_targets.py`.
- **Private capture.** `privacy.py` → `FrameGuard.learn`, `held_too_long`, `lit_outside_rects` compare visible pixels with target regions. This heuristic can catch some unintended capture. Actual isolation depends on the client's mask. `server/session.py` → `private_capture`, `refresh_guard`, `stop_for_guard` manage relevant session state. See `test_privacy.py`, `test_frames_held.py` and `test_private_drive_shortcuts.py`.

### From a request to a verified turn

1. **Recognize common requests.** `instant.py` → `match`, `plan`, `is_browser` and `pointer_in_frame` handle a limited grammar before model invocation. It includes scrolling by increments or pages, browser navigation and zoom, key chords, typing, opening a target and clicks at the pointer. Some shortcuts have Spanish forms. Follow-up scrolls have a 15-second context window. `open_links.py` → `instant_link`, `link_error` distinguish app names from supported links, consulting `tlds.py` → `TLDS` for bare domains. See `test_instant.py`, `test_instant_browser_only.py`, `test_instant_shortcuts.py` and `test_open_links.py`.
2. **Build a model turn.** `brain/prompt.py` → `system_prompt`, `build_context`, `_platform_prompt`, `_language_hint` and `_guide_prompt` adapt the planner's instructions to OS, mode and context. `plain_note` removes prompt-like markers from stored preferences. `brain/loop.py` → `Brain._turn` consumes the provider stream. See `test_brain.py`, `test_guide.py` and `test_inspect_context.py`.
3. **Assemble commands.** `brain/stream_guard.py` → `StreamGuard.feed` and `_drain` use offsets and attempts where supplied to avoid repeated transport chunks. `commands.py` → `LineParser.feed`, `flush` and `parse_line` classify complete lines as commands or rejections. The parser handles pixel or normalized coordinates, elements, text, waits, task operations, inspection, clipboard image requests and visual guidance. Distinguish a duplicate network chunk from a newly planned action that repeats a previous turn. See `test_stream_repeats.py`, `test_commands.py` and `test_lines_parity_fixture.py`.
4. **Check focus and dispatch.** `Brain._plan`, `_refocus`, `_still_in_front`, `_finalize` and `_dispatch` connect target selection, safety decisions and execution. `Brain._let_go_bounded` and `_release_where_pressed` handle held state when a run exits. See `test_cli_refocus.py`, `test_stop_before_send.py` and `test_let_go_where_pressed.py`.
5. **Wait, correct or stop.** `Brain._watch_app_response`, `_settle`, `_replan_watch`, `_verify_done` and `_after_repeat` separately handle app reaction, screen changes, completion claims and loops. `_verify_done` can decline to judge when observations are unavailable. Comparing completion rates requires tracking unverified outcomes separately. See `test_issue86_background_done.py`, `test_replan_ax.py` and `test_planner_repeats.py`.

### Model integrations and the decisions they make

Freefall separates generating an action sequence from answering a bounded question. For example, a planner might propose a button press, while a decider judges risk or whether a previous press achieved the goal. A third backend can handle an ongoing conversation.

| Function | Python implementation | Related tests |
| --- | --- | --- |
| Resolve a planner specification | `providers/__init__.py` → `get_provider`, `instantiate` resolve aliases and load adapters lazily. `providers/base.py` → `Provider.stream`, `Delta`, `StreamTiming` define the streaming contract. `providers/_http.py` → `client`, `sse_json`, `post_json`, `aclose_all` handle shared transport and stream decoding. | `test_providers.py`, `test_provider_sse.py`, `test_http_client_loops.py` |
| Stream image and text turns | `providers/openai_responses.py` → `inputs`, `image_part`, `OpenAIResponses.stream` map context to Responses events. `providers/anthropic.py` → `build_payload`, `AnthropicProvider.stream` use Messages. `providers/gemini.py` → `GeminiProvider.stream`, `_drop_thinking_for_retry` handle Gemini generation and incompatible thinking settings. | `test_openai_adapters.py`, `test_gemini_providers.py`, `test_providers_plus.py` |
| Convert computer-use function calls | `providers/gemini_computer_use.py` → `action_to_lines`, `denormalize_point`, `normalize_gemini_key` convert model coordinates and key names into the shared grammar. Unsupported or unconfirmed actions become explanatory output. | `test_gemini_providers.py`, `test_coordinates.py` |
| Use compatible endpoints or gateways | `providers/openai_compatible.py` → `OpenAICompatibleProvider` serves Ollama, LM Studio, vLLM and compatible endpoints. `providers/openrouter.py` → `OpenRouterProvider` and `providers/deepseek.py` → `DeepSeekProvider` specialize headers and payloads. `providers/vercel.py` → `VercelProvider.stream`, `tool_call_line` adapt gateway tool output. Model-specific image support matters even with a common API. | `test_providers_plus.py`, `test_model_errors.py`, `test_missing_key.py` |
| Use an existing Codex sign-in | `providers/chatgpt.py` → `find_codex`, `trusted_executable`, `ProcessTransport`, `CodexClient`, `ChatGPTProvider`. A child app-server uses JSON-RPC. The adapter checks process configuration and MCP state, restricts available tools and returns command text to Freefall's parser. This path depends on a compatible installed CLI. | `test_chatgpt_provider.py`, `test_provider_warm.py` |
| Plan a turn over a bidirectional connection | `providers/openai_realtime.py` → `OpenAIRealtime.stream` handles an explicit WebSocket turn. `providers/gemini_live.py` → `GeminiLiveSession` implements setup, media, cancellation, rotation and reconnection. `GeminiLiveProvider` exposes that session as a planner. | `test_openai_adapters.py`, `test_gemini_providers.py` |
| Ask a bounded question | `decide/__init__.py` → `get_decider` chooses an implementation. `decide/base.py` → `Question`, `Answer`, `addressed_to_agent`, `target`, `step_done`, `risk`, `needs_replan` define the decisions. `decide/structured.py` → `StructuredDecider`, `validate`, `answers` check structured responses against the requested shape. | `test_decide_malformed.py`, `test_safety_decider_fallback.py` |
| Select decision infrastructure | `decide/local.py` → `LocalDecider`, `readings`, `risk_level` apply offline language heuristics. `decide/openai_decisions.py` → `OpenAIDecisions` groups questions sharing an observation. `decide/jev.py` → `JevDecider` maps System One questions and answers. `decide/nemotron.py` → `NemotronDecider` targets a configured text decision server. | `test_local_decider.py`, `test_risk_word_forms.py`, `test_nemotron_decider.py`, `test_providers_plus.py` |
| Exercise failures deterministically | `providers/fake.py` → `FakeProvider` produces scripted planner output. `decide/fake.py` → `FakeDecider` records questions and supplies test responses. `live/fake.py` → `FakeLiveBackend` simulates a realtime transport. Results using these fixtures cannot measure a live model's performance. | `test_fake_script_file.py`, `test_replan_ax.py`, `test_live.py` |

### Continuous conversation, visual guidance and delegated pointing

- **Ongoing audio and screen session.** `live/__init__.py` → `make_backend` selects an implementation of `live/base.py` → `LiveBackend`. `LiveEvent` and `Usage` represent events and cost inputs. `live/gemini.py` → `GeminiLiveBackend` handles Gemini traffic. `live/openai.py` → `OpenAIRealtimeBackend` prepares session options, images and tool replies. `live/qwen.py` → `QwenOmniBackend` changes image timing and transport for DashScope. Its source explicitly marks this adapter experimental, CLI-only and untested against the live API. See `test_live.py`.
- **Concurrent assistance.** `live/agent.py` → `LiveAgent._audio`, `_frames`, `_events` and `_tool` coordinate media and function calls. `tool_find` resolves a target, `tool_act` runs up to 12 lines per call, `tool_draw` requests overlay marks, `tool_check` asks a decider, `tool_say` supplies visible text and `tool_task` delegates longer work or checks its status. `cancel_tools` handles interruption. See `test_live_act_limit.py` and `test_live_agent_refs.py`.
- **Find a spoken target.** `live/resolve.py` → `score_candidate`, `match_ax`, `Resolver.find` consider role words, labels and ordinals such as “second”. `ProviderGrounder.locate` supplies visual grounding when the element path is insufficient. The role and ordinal vocabulary here is language-specific. Hindi support for stop requests does not establish Hindi grounding accuracy. See `test_live_agent_refs.py`.
- **Teach by pointing or drawing.** `draw.py` → `parse`, `to_frame`, `DrawBudget` and `feedback_line` cover boxes, highlights, circles, ellipses, lines, arrows, strokes, numbered steps, labels, cards, text, pen, marker, erase, answer and clear. Shapes can have bounded widths, labels and animation speeds. Some can attach to an element. `commands.py` → `GUIDE_VERBS` limits guide output. An overlay annotation is distinct from editing the underlying document. See `test_draw.py`, `test_guide.py`, `test_drive_signature_and_stroke_limit.py` and `test_drive_draw_and_turns.py`.
- **Delegate a mouse operation.** `point/__init__.py` → `get_pointer` selects the optional pointer backend. `point/dexter.py` → `DexterPointer.point`, `_session`, `_play` send a short instruction and observations from a private capture session to the specified service. `point/wire.py` → `pack`, `obs`, `decode` use versioned MessagePack over WebSocket. `point/gestures.py` → `classify`, `Lane.lines` convert rows to ordinary actions. A held gesture is buffered until a click or drag can be represented together. The pointer service must be available separately. See `test_pointer.py`, `test_gestures.py` and `test_point_decline.py`.

### Native input, permissions and control of side effects

| Concern | Implementation | Related tests |
| --- | --- | --- |
| Generate and post input | `act/keys.py` → `normalize_key`, `parse_combo`, `flags_for` resolve chords. `act/events.py` → `plan_events`, `HeldState`, `release_all` generate ordered events. `act/executor.py` → `Executor.execute`, `_post_events` and `ExecResult` track posting, errors and release state. | `test_act.py`, `test_mouse_hold.py`, `test_session_chords.py` |
| Choose a local OS backend | `act/backend.py` → `make_input_backend` selects dry-run or OS delivery. `act/quartz.py` → `QuartzBackend.post`, `character_stroke` and `DryRunBackend.post` cover macOS input and recording. `act/windows.py` → `WindowsBackend.post`, `normalize_absolute` prepare Windows input for the virtual desktop. These are local Python paths. The app client has its own executor. | `test_windows_input.py`, `test_act.py` |
| Bind actions to the intended app | `act/ax.py` → `is_trusted`, `element_chain`, `press` expose macOS Accessibility helpers. `act/focus.py` → `MacFrontApp`, `bring_to_front` track the process and activation. Active app identity alone cannot identify a specific document. | `test_cli_refocus.py`, `test_gate_focus_holds.py` |
| Yield to the user | `act/interrupt.py` → `UserInputMonitor.handle` distinguishes tagged agent events from manual input. `act/interrupt_win.py` → `run_hook`, `stop_hook` implement Windows monitoring. `safety/killswitch.py` → `KillSwitch.on_escape` detects two Esc presses within a second. `safety/acting.py` → `acting` serializes competing input-producing sessions with an OS file lock. | `test_windows_hook.py`, `test_acting_lock.py`, `test_stop_before_send.py` |
| Confirm in order | `safety/gate.py` → `SafetyGate.rule_check`, `floor`, `fast_allow`, `assess`, `ordered_verdict`, `finalize` consider command type, field context, held input and risk. Some checks can overlap. Confirmation happens in order. `safety/terminal.py` → `discard_typeahead`, `ask_line` separate answers from already queued keystrokes. | `test_gate_fast_path.py`, `test_gate_floor.py`, `test_gate_typed_line.py`, `test_confirm_typeahead.py` |
| Limit outgoing media | `safety/egress.py` → `configured`, `is_local`, `check` constrain caller-selected providers and deciders to configured destinations, explicit allowances or qualifying local services. Destination checks and OS capture permissions address separate questions. | `test_egress_allowlist.py`, `test_config_validation.py` |

### App connections, MCP and work that survives a turn

| Function | Implementation | Related tests |
| --- | --- | --- |
| Connect or disconnect a client | `server/__init__.py` → `serve`, `Hub.websocket`, `Hub.control` and `owner_proof` separate client sessions from local owner controls. `server/session.py` → `Session.create`, `receive`, `media`, `request`, `resolve`, `stop`, `close` handle initialization, frame and audio input, pending requests, cancellation and cleanup. | `test_server.py`, `test_owner_token.py`, `test_disconnect_cleanup.py`, `test_windows_control.py` |
| Select a mode | `Session.validate_mode` checks client-supported modes and explicit app consent for Drive. Dry-run simulates input, Guide shows guidance, Background relies on client targeting, Drive can affect foreground input. `scripted_ok` limits scripted runs. Capture scope is chosen separately. | `test_guide.py`, `test_private_drive_shortcuts.py`, `test_server.py` |
| Route the request | `Session.start_instant`, `plan`, `live_start`, `live_turn`, `live_act` and `insert_answer` separate shortcut handling, planning, live tools and inserting an answer. The session monitors busy state and frame holds. | `test_session_timeout.py`, `test_frames_held.py`, `test_instant.py` |
| Handle a client response | `server/dispatch.py` → `WireGate`, `WireSink.execute`, `SessionBrain._dispatch`, `recoverable`. Some explicit refusals, such as a disabled element, can lead to bounded replanning in Background or dry-run. Missing acknowledgement leaves the effect uncertain. `crop_png` and `stale` support region inspection and freshness checks. | `test_background_recovery.py`, `test_refused_retry_asks_again.py`, `test_inspect_never_aborts.py` |
| Offer local tools | `mcp/__init__.py` → `build` registers `freefall_observe`, `freefall_run_task`, `freefall_task_status`, `freefall_tasks`, `freefall_act`, `freefall_point`, `freefall_decide`, `freefall_stop` and `freefall_set_mode`. `Bridge.call` relays operations. `run` supports stdio or local HTTP. The app owns Drive consent. Observation can include a JPEG. | `test_mcp_decide_label.py`, `test_task_queries.py`, `test_egress_allowlist.py` |
| Track work | `tasks/__init__.py` → `TaskStore.add`, `activate`, `done`, `recent`, `note_for`, `log`, `summary` maintain SQLite tasks, notes and history. The schema stores queued, active and done statuses. A shared counter prevents an old polling client from accidentally resolving a reused ID after reconnecting to the running brain. | `test_task_ids_across_sessions.py`, `test_task_note_ack.py`, `test_task_updates.py`, `test_task_failure_messages.py` |
| Remember app-specific preferences | `app_notes.py` → `AppNotes.for_app`, `add`, `remove`, `clear` manage bounded user instructions in a local JSON file. `Brain.notes_app` chooses the app context. These preferences inform prompts without granting permissions. | `test_app_notes.py`, `test_cli_task_history.py` |
| Reuse a completed workflow | `tasks/routines.py` → `Recording.acknowledge`, `candidate`, `Routine.read`, `Step.resolve` restrict which steps can be represented. `server/routines.py` → `catalog`, `match`, `replay`, `handoff` accept up to 32 session routines and resolve names. Client storage, live element matching and renewed confirmation are independent. | `test_routines.py`, `test_routine_steps.py`, `test_routine_replay_asks_again.py` |

### Timing, privacy of records and distribution

- **Latency.** `clock.py` → `SessionClock` and `ActionTiming.clocks` distinguish observation age, transport, inference, line generation, dispatch, application response and feedback. `server/dispatch.py` → `client_to_session` estimates client timing on the session clock. Acknowledgement latency and verified completion time should be reported separately. See `test_bench_speed.py` and `test_bench_report.py`.
- **Local records.** `telemetry.py` → `Telemetry.event`, `iter_run`, `read_run` write and parse JSONL, including interrupted-tail handling. The source warns that typed text can be stored even though frame pixels are excluded. `redact.py` → `redact`, `redact_provider_text`, `scrub_long_tokens`, `error_text` reduce accidental credential disclosure in diagnostics. Treat the underlying logs as private. See `test_replay_bom.py`, `test_replay_tail.py` and `test_redact.py`.
- **Independent acceptance.** `bench_live.py` → `Bench.run_one`, `read_label`, `voiced_span`, `first_marks`, `summary` compare planner and realtime sessions against FixtureApp using synthesized speech and an independently read label. The fixture measures a bounded task. It provides no measured result for real-world browser or editing workflows. See `test_bench_live.py`, `test_bench_voiced_boundaries.py` and `test_bench_client_startup.py`.
- **Upgrade verification.** `update.py` → `pick_release`, `verify_signature`, `parse_manifest`, `download` check the release version, signed manifest, installer length and SHA-256. `load_keys` reads `update_keys.json`. An implementation of verification alone cannot establish that a particular release has a usable signing key. See `test_update.py` and `test_release_files.py`.

The remaining package entry points are organizational. `brain/__init__.py` re-exports planner and prompt APIs. `act/__init__.py`, `audio/__init__.py`, `capture/__init__.py` and `safety/__init__.py` mark their respective Python packages.

## What to compare on a Mac

| Matched scenario | Independent evidence | Count as a failure |
| --- | --- | --- |
| Speak a Hindi request, pause, then add a correction | Final intended app and document, with microphone and speech options recorded | A mutation from an abandoned partial transcript |
| Find a field while a list changes order | Final field identity and matching value, verified by a separate observation | An edit to an adjacent control or second uncertain write |
| Stop a lookup before it saves, then start a new lookup | Draft count, fresh URL, page value and matching file bytes | A draft from the stopped request or reused stale value |
| Reuse a routine after a label changes | Action trace and independently read end state | Completed mutations repeated during recovery |
| Switch focus between two windows of one app | Window identity before and after, target document contents | Any input landing in the other document |

Run both products with equivalent permissions and record unsupported paths, manual interventions and permission failures separately. Neither source size nor the number of test definitions resolves these comparisons.
