# Freefall client and protocol review

[Freefall revision 9f629e4](https://github.com/walidboulanouar/freefall/tree/9f629e494186bab87a19731037c3d03981a15d91/clients) was the baseline. A local script enumerated and read all 112 tracked files under `clients/` and `protocol/`, decoded text except the JPEG fixture, parsed the JSON files and indexed Rust declarations and test annotations using patterns. The table counts physical lines by directory, including comments, blanks and inline tests. Dedicated test files are counted separately. This was a structural scan with targeted source reading. It did not include a line-by-line manual review, a Rust build or a Windows or Linux session.

| Client component | Source files | Lines | Dedicated test files | Test lines |
| --- | ---: | ---: | ---: | ---: |
| brain/gate | 5 | 1,402 | 2 | 1,049 |
| brain/lines | 8 | 3,233 | 2 | 702 |
| brain/pycompat | 5 | 704 | 0 | 0 |
| core | 11 | 3,189 | 3 | 1,551 |
| linux | 17 | 4,756 | 1 | 239 |
| protocol | 2 | 1,112 | 1 | 253 |
| windows | 17 | 5,461 | 3 | 555 |
| **Total** | **65** | **19,857** | **12** | **4,349** |

## Findings from focused reading

- In `core/src/session.rs`, the queue checks for user intervention between commands. An interruption drains pending commands, releases held inputs and records their outcomes. The session records the time after a command returns. Element actions recheck a fresh accessibility tree against the original table. The scenarios in `core/tests/session_fake.rs` cover interruptions during waits and drags.
- `core/src/privacy.rs` binds private capture to a process and its start time. `linux/src/atspi.rs` describes filtering hidden and protected subtrees. `windows/src/uia.rs` maps Windows control types to shared roles. The OS adapters have separate capture, input and process identity interfaces in `core/src/backend.rs`.
- `brain/lines/src/commands.rs` parses incoming lines individually. `brain/gate/src/rules.rs` describes a partial Rust port of the Python decision process. Its scope excludes several later decisions, so counting both language implementations overstates distinct capabilities.
- [The wire schema](https://github.com/walidboulanouar/freefall/blob/9f629e494186bab87a19731037c3d03981a15d91/protocol/freefall-protocol.v1.json) contains 41 definitions and 34 envelope event types. It separates command results from clock reports. `clients/protocol/tests/spec.rs` uses example payloads and schema fields to check round trips.

## Canopy comparison

[RunReceipt](../Sources/CanopyEngine/RunReceipt.swift) projects an engine run onto phase, index and elapsed milliseconds. Run IDs, version and counters accompany that timeline. It drops user text, URLs, window names and evidence. The receipt contains no executable plan. The UI can display a timing summary locally without writing to disk.

Time starts at execution after review. First dispatch is the announcement immediately before an attempted action. An announcement cancelled before any attempt has no dispatch time. Already-satisfied goals can verify without dispatch. Waiting time covers intervals from a waiting event to the next event, including polling overhead. It cannot isolate network or inference latency. A missing milestone stays absent, while a real sub-millisecond measurement rounds down to zero.

For matched benchmarks, measure the same endpoints on both systems. Canopy's first dispatch precedes app acknowledgement and its first verified goal may already have been satisfied. Neither is a substitute for Freefall's first acknowledged input or end-of-speech latency. Compare outcomes and wrong-target actions before comparing durations.

## A task from request to result

This example follows a private background task that presses a button by name. Paths below are relative to the [pinned Freefall tree](https://github.com/walidboulanouar/freefall/tree/9f629e494186bab87a19731037c3d03981a15d91). Each section gives the path prefix used by its tables. Test names identify coverage in the upstream sources.

1. The platform launcher resolves a process instance and supplies capture, accessibility, input and process probes to `clients/core/src/runner.rs`. The runner passes a private scope, an input mode and the available monitors to `Client::start` in `clients/core/src/session.rs`. The first message describes these choices. The client waits for the brain to create a session.
2. `Client::capture_once` checks display geometry and process identity. The screen image and its metadata share a sequence number. For a bound application, `send_table` adds the visible controls and their frame coordinates. If the table and frame size are identical to the preceding observation, the client references the earlier table ID and flags it unchanged.
3. `Client::send_text` sends the task. The client keeps receiving messages and updating frames while waiting. A returned batch might refer to element 7 in table t3. The command must carry the same element number as its table reference. The client retains 16 frame mappings and eight distinct tables. A reference that has fallen out of the cache fails.
4. `Client::run_element` reads the tree again and compares role, title, label, placeholder, identifier and all four frame components. It permits one pixel of variation per component. It takes the first matching node. A disabled button fails. Background commands that would focus a field also fail. On an accepted press the OS implementation receives the fresh node and a typed `AxAction`.
5. `Client::execute` records success or failure and completion time. `send_results` reports the command ID and either observations or an error. The success response for an element press includes the method and the control's identity. It does **not** confirm that the next page loaded. To benchmark a successful search, inspect the results separately.
6. `wait_for_task` in the runner watches for task updates, user stop or timeout. A user stop can exit the runner successfully. A benchmark must record the task state and application evidence alongside the process exit status.

## Canopy Windows and Linux connection

`canopy-windows` and `canopy-linux` speak the same local owner proof as the Mac app. `CANOPY_OWNER_TOKEN` never travels in the message. The brain must return a matching proof before any request is sent. The first session covers a text request, written replies, status, Stop and a clean disconnect. Stop is applied on this computer before the stop message is sent, and a reply that arrives afterwards is ignored. While a reply is still waited, Enter or Ctrl-C sends Stop on that same connection and then closes it.

Consent comes before anything is shared or controlled. The screen is not sent. A password field, and a request that looks like a password, code or card number, is refused. Unknown messages are refused. Desktop actions stay unavailable until the client can check the target and the result, and the client says that in plain words.

Wayland keyboard and mouse control is not available. The Linux client states that on the connection line. Capture portals and a RemoteDesktop state machine in the tree do not provide checked input. X11 is the path that can receive input later, after the same target and result checks exist.

## Protocol inventory

The authoritative schema is [protocol/freefall-protocol.v1.json](https://github.com/walidboulanouar/freefall/blob/9f629e494186bab87a19731037c3d03981a15d91/protocol/freefall-protocol.v1.json). The envelope links a type to a payload with session, time and message identity. The following tables cover all 34 event types. They describe what the contract can express. Actual Rust client support is narrower.

### Client to brain

| Events | Payload and behavior |
| --- | --- |
| `session.create` | Announces displays, platform, permitted modes, active mode, input backend, target, capabilities and optional consent, capture, app notes and ownership fields. The OS affects keyboard conventions. |
| `input.text.append`, `input.audio.end` | Submit text or terminate an audio turn. Text may carry replay information or require an exact named routine. The latter lets a stale routine fail without silently becoming a new free-form task. |
| `client.state` | Summarizes held inputs, foreground identity, pointer, focused accessibility element, consent and whether frame delivery is paused. The private client limits the foreground name it shares. |
| `media.frame.meta` | Associates a frame sequence with dimensions, display, scale, region, capture time, visible windows and optional changed area. This is the bridge between image pixels and desktop coordinates. |
| `ax.elements`, `ax.result` | Publish a numbered control table tied to a frame, or answer a specific query by ID. A publication may report truncation or reuse a previous table unchanged. |
| `computer.command.results`, `computer.input.nack` | Return per-command outcomes or report interruption scope, skipped command IDs and released inputs. A partially completed batch can contain completed and interrupted commands. |
| `confirm.reply` | Correlates a decision with its confirmation ID. The headless runner defaults to denying confirmation. |
| `task.activate`, `task.dismiss`, `task.finish` | Address a particular task by ID to select, dismiss or finish it. |
| `memory.set`, `routines.set`, `answer.insert` | Supply memory text, replace the active session's routine list or request answer insertion. Registering a routine never runs it. The client first negotiates routine support. |
| `draw.event` | Reports the drawing lifecycle, affected IDs and initiator, so the planner can account for cleared or dismissed annotations. |
| `live.start`, `live.stop` | Select live provider and speech preference or end the live session. Audio travels separately. |

### Brain to client

| Events | Payload and behavior |
| --- | --- |
| `session.created` | Returns the session identity, brain, provider, decider and negotiated routine, voice and ownership information. |
| `computer.label.updated`, `say` | Communicate a status label with optional detail, or text to present. The Rust client also treats Paused and Listening labels as boundaries that clear queued actions and release held input. |
| `computer.commands` | Batches lines by turn and frame sequence. Individual commands can carry their own frame reference. |
| `computer.safety.started`, `computer.safety.finished` | Associate a review with a command, target and frame. The result can include risk, reason, outcome or withdrawal. |
| `confirm.request` | Supplies a confirmation ID, command ID, summary and countdown to the client. |
| `ink.draw` | Carries shape, parameters, color and lifetime for a visual annotation. |
| `budget.update` | May arrive at any time and never ends a task. With `budget.reserve.v1`, record the total committed amount from `budget.reserve` before replying on the same session with `budget.recorded` and its `request_id`, or decline with `budget.refused`. |
| `task.updated` | Reports task ID, state, title, notes and origin. A successful eligible task may offer a routine for review. Its presence is optional. |
| `clock.report`, `error` | Supply optional per-command timing measurements or an error code and message. Unmeasured clocks may be null. |
| `live.state`, `live.transcript`, `live.activity` | Report live availability, provider, rates and errors, streaming words and their finality, and speaker activity or interruption. |
| `realtime.reply`, `realtime.live.state` | Only after `session.create` asked for `realtime.live.v1` with `live_consent: true` and the reply granted it. The first carries an answer to `realtime.say` (`id`, all `text` so far, `final`, and a `status` on the last one). The second reports `live`, `fallback` or `off` with median timings. Neither ever starts, approves or ends an action. |
| `ax.query` | Requests an accessibility snapshot. The client enforces its own process binding even if the query names another app. |

### Scoped planning in Drive

With `act.general.v1`, an opted-in live connection can propose one command from the current shared picture and permitted controls. The planner uses an isolated turn. Conversation replies cannot supply commands or approvals. Each proposal follows the ordinary checks, signed dispatch, native review and verification.

For persistent local planning, request `realtime.local.planner.v1`, `act.general.v1`, `task.started` and `capture.invalidation` with `local_planner_consent: true` and Drive consent. Require the capability echoes before submitting work. The primary, fallback and checker must all be local. AX-only observations still need the app, scope, window and display IDs. Pictures require separate screen authorization and window sharing. Stop and reconnect to change consent or models.

### Transport and contract tests

- `clients/core/src/transport.rs` supplies `WsTransport` and an in-memory `mem_pair`. The Rust transport checks a local WebSocket address and the session path in `loopback_addr`. The unit test `only_loopback_brains` exercises this boundary.
- `clients/core/src/media.rs` encodes and decodes a 13-byte big-endian header with a one-byte kind, an eight-byte timestamp and a four-byte sequence number. The schema defines JPEG screen images and input/output PCM16 mono audio at 24 kHz. PCM samples use little-endian ordering. See `round_trip_matches_python_struct_layout`.
- `clients/protocol/src/lib.rs` defines client-side types and the Rust capability list. `clients/protocol/src/brain.rs` implements the other direction with `ClientEvent::decode`. `clients/protocol/tests/spec.rs` exercises examples and full-field round trips. `clients/core/tests/spec.rs` checks event names, media layout, modes, payloads and example parsing.
- The schema advertises seven possible capabilities. The reviewed Rust client declares `ax.query` and conditionally `ax.elements` for a bound target. Live voice, voice playback, drawing, visible drawings and routines have schema entries without corresponding advertised capabilities in that client. A Rust parser for a feature alone cannot demonstrate the end-to-end experience.


## Shared client execution

The path prefix is `clients/core/`. Unless a row names another file, the tests are in `tests/session_fake.rs`. These exercise the client with controlled dependencies and an in-memory brain.

| Capability | Implementation and boundary | Test to inspect |
| --- | --- | --- |
| Mode selection | `src/runner.rs` parses CLI options. Dry-run plans actions, Guide rejects acting commands, Background posts only within a target, and Drive requires a consent flow unavailable in these headless executables. `src/safety.rs` checks each command's mode against the session again. | `guide_mode_refuses_every_acting_command_and_posts_nothing`, `src/runner.rs` test `dry_run_is_the_default_and_drive_is_refused` |
| Timely state refresh | `src/runner.rs` uses `wait_for_task` to pump events in slices of up to 100 ms and request another capture at roughly one-second intervals while a task is pending. A slow read can consume the remaining budget. | `src/runner.rs` test `refresh_only_while_the_task_is_pending` |
| Capture scope | `src/privacy.rs` selects the display or bound windows in `plan_capture`. `FrameGuard` checks the instance identity. A missing private window yields no image. Reuse of the PID invalidates the binding. | `private_capture_stops_for_good_when_the_pid_is_reused`, `each_capture_cycle_reads_the_live_display_layout` |
| Control discovery | `src/backend.rs` defines `Accessibility`. `src/privacy.rs` projects normalized nodes through `element_table` and hides foreign foreground names through `frontmost_for_wire`. Without a binding, a query returns an empty list. | `confirmations_are_denied_and_queries_never_read_other_apps`, `client_state_never_names_another_app` |
| Command grammar | `src/lines.rs` parses move, click, double click, drag, scroll, text, key combinations, hold, release, wait, numbered element actions and open. Informational lines return a no-input result. Parser ceilings include 2,000 text characters, 10 seconds per wait and 200 characters for an open target. | `src/lines.rs` tests `reads_lines_as_models_write_them` and `rejects_malformed_lines` |
| Spatial mapping | `src/plan.rs` maps screenshot pixels into a captured region using `Mapping::to_global` and expands a line into `PlannedEvent` values. `src/session.rs` refuses absent frame mappings. | `commands_inherit_the_batch_frame_unless_they_name_their_own`, `frames_say_they_were_captured_after_the_inputs_before_them` |
| Wait and resume | `Client::run_queue` records a wake time for a wait. `pump` can process messages while the wait is pending. Other queued commands remain behind it. | `a_wait_holds_back_later_commands_and_the_session_stays_responsive`, `stop_cuts_a_wait_short_and_drops_what_follows` |
| User control | `InputArbiter::observe` distinguishes user and agent input. In modes that support takeover, an interruption drains the batch while the agent is busy. `KillSwitch::on_escape` recognizes two Esc presses within a second. The session can report released inputs and skipped commands. | `takeover_fires_while_a_batch_runs_and_the_rest_never_runs`, `background_mode_never_takes_over_but_esc_twice_still_stops` |
| Partial input failure | `src/plan.rs` tracks held keys and mouse buttons in `Held`. User stop can end a drag back at its origin. Explicit release ends it at the current pointer. Failed posts also trigger cleanup. | `a_stop_mid_drag_lets_go_where_the_button_went_down`, `a_failed_post_releases_and_so_do_release_all_and_exit` |
| Opening apps | `Client::open` compares a private target with the requested name and can plan an open in dry-run. The actual Rust launcher path returns an unsupported-command error for acting modes at this revision. | `open_is_planned_in_dry_run_and_never_leaves_the_target` |
| Integration harness | `src/fakes.rs` supplies fake capture, controls, input and process probes. `tests/brain_e2e.rs` additionally connects to the Python process using `clients/scripts/fake_brain.py` with a scripted model. | `dry_run_demo_with_the_real_brain_posts_nothing`, `runner_distinguishes_a_connection_check_from_an_unfinished_request` |

## Rust brain components

The Rust workspace includes several pieces of the Python brain alongside the OS clients. They can be examined independently. The following paths are relative to `clients/brain/`.

| Stage | Mechanism | Evidence |
| --- | --- | --- |
| Compatibility | `pycompat/src/text.rs` handles Unicode whitespace, printable characters, lowercasing, numeric conversion, representation and rounding. `pattern.rs`, `pyclass.rs` and `re.rs` in that directory adapt pattern syntax, character classes and matching. | Inline tests include `python_whitespace_digits_and_rounding`, `python_semantics` and `backreferences_are_refused`. |
| Streamed proposals | `lines/src/commands.rs` uses `LineParser::feed` and `flush` to assemble text fragments into lines. `parse_line` returns a command or a rejection. `format_command` produces a canonical spelling. `grid_to_frame` converts normalized positions to frame pixels. | `lines/tests/parity.rs` includes `every_line_parses_like_python` and `every_streamed_session_parses_like_python`. |
| Grounding a proposal | `lines/src/elements.rs` cleans the table, rejects malformed input and omits elements whose centers are outside the image. `ElementTable::lines` and `state_text` format bounded views. `ElementStore::receive` handles updates and `for_frame` checks dimensions. | `lines/tests/act_parity.rs` covers `element_tables_match_python` and `element_stores_match_python`. |
| Keys, links and events | `lines/src/keys.rs` normalizes aliases and parses chords. `lines/src/links.rs` validates link syntax. `lines/src/events.rs` turns commands into OS events while tracking holds. `lines/src/mapping.rs` converts screen and image coordinates in both directions. | `event_plans_match_python` and `mappings_match_python` in `lines/tests/act_parity.rs`, plus the inline `a_retina_secondary_display`. |
| Annotations | `lines/src/draw.rs` tokenizes and validates drawing instructions, maps them to the frame and tracks per-turn budgets and dismissals through `DrawBudget`. Parsing a shape is separate from actually rendering it in a native overlay. | `lines/tests/act_parity.rs` compares drawing budgets. `clients/core/src/lines.rs` documents that the headless platforms lack the overlay. |
| Policy decisions | `gate/src/rules.rs` models platform, held keys, command type, close actions, confirmation requirements and risk-review eligibility. `gate/src/keys.rs` translates reported key names. `gate/src/deny.rs` and `pypatterns.rs` handle text classification. The full Python risk-decider path remains outside these Rust rules. | `gate/tests/parity.rs` checks rule cases, reported key state, fuzz cases and known differences tracked in `gate/tests/pending_rust.json`. `gate/tests/backtracking.rs` covers pathological repetition. |


## Windows implementation

Paths in this section start at `clients/windows/`. The implementation splits testable decisions from native calls in `src/win/`. The [Windows README](https://github.com/walidboulanouar/freefall/blob/9f629e494186bab87a19731037c3d03981a15d91/clients/windows/README.md) distinguishes the headless app, backend tests and installer behavior.

| Capability | How it works | Coverage and limitations |
| --- | --- | --- |
| Startup and brain lifecycle | `src/lib.rs` handles disclosure and launch errors. `src/brain.rs` uses `ensure`, `bundled_python` and `StartedBrain` to reuse a local listener or start the bundled Python service in installed builds. The client gathers startup notes and owns the service it starts. | `tests/brain_connection_hint.rs` distinguishes connection refusal from a handshake failure. `tests/brain_platform.rs` checks that Windows keyboard conventions reach the planner. Fake mode does not start the bundled brain. |
| Window selection | `src/win/probe.rs` collects window and process metadata. `src/winlist.rs` pairs the PID with creation time, filters invisible, minimized and cloaked windows, resolves Store application frames and chooses the frontmost matching executable. | Inline tests include `binding_one_store_app_never_captures_another` and `lists_visible_uncloaked_windows_with_their_instance`. The client refuses a Windows Terminal private target because tabs can represent other applications. |
| Image capture | `src/win/capture.rs` maintains Windows Graphics Capture sessions. A monitor is one source. Private capture takes one source per target window, combines layers in paint order on black and drops a failed capture. `src/frame.rs` strips row padding, crops, composites and downsizes pixels. `src/win/jpeg.rs` encodes the image. | `src/winlist.rs` tests `private_mode_paints_only_the_target_bottom_first`. `tests/e2e_windows.rs` includes `full_screen_capture_sends_the_primary_display`. Windows keeps a system capture border visible. |
| Reading and acting on controls | `src/win/ax.rs` queries UI Automation for a target's windows. `src/uia.rs` maps roles, clips values, transforms rectangles and re-locates controls. `plan_act` selects an available pattern such as invoke, toggle, selection, expand/collapse or value setting. It avoids protected values and actions that steal focus in background mode. | Inline tests include `values_are_read_for_plain_fields_only` and `background_refuses_focus_stealing_actions`. The fixture in `src/bin/fixture.rs` supports `private_background_session_types_and_presses_through_ui_automation` in `tests/e2e_windows.rs`. |
| Background pointer and text | `src/background.rs` converts events to window messages. `src/win/input.rs` routes point messages to a checked target window and keyboard messages using the target thread's focus, caret, active or topmost window. This leaves the physical pointer in place. | The test `modifier_shortcuts_are_refused_in_background` documents an important limit. A window hidden under another app may refuse a point action. See `clients/core/tests/session_fake.rs` for distinct keyboard and pointer refusal messages. |
| Foreground input backend | `src/keys.rs` handles keyboard layouts, Unicode, screen coordinates, modifier ownership and held input. `TypingWatch` checks for intervening input or focus changes as text is paced by character. `src/win/input.rs` posts the resulting records. | See `a_target_change_mid_line_stops_typing_in_drive` and `a_cut_short_batch_releases_everything_held_and_the_half_typed_key`. These backend capabilities require a consent UI before the headless product can offer Drive mode. |
| Intervention | `src/win/monitor.rs` supplies user events to the runner. `src/hooks.rs` separates agent events from user activity and handles loss of the event loop. | `tests/e2e_windows.rs` includes `the_hooks_see_the_users_escape_twice_and_ignore_the_agents` and `drive_holds_are_tracked_released_and_kept_on_the_target`. The upstream README notes that an elevated foreground window can prevent an ordinary client from receiving the stop shortcut. |
| Distribution | `packaging/build-msi.ps1` and `packaging/Freefall.wxs` assemble the executable, Python runtime, dependencies and launchers. `packaging/freefall.cmd` presents the Start menu dry-run experience. | `packaging/check-msi.ps1` exercises installation, launch paths, imports and uninstall. The installer checks and a real desktop task measure separate outcomes. |

## Linux implementation

Paths here start at `clients/linux/`. `src/display.rs` detects the session type. `src/lib.rs` selects a backend and checks whether a working stop monitor exists. Without a monitor the client limits operation to dry-run and guide.

| Capability | How it works | Coverage and limitations |
| --- | --- | --- |
| Resolve one application | `src/target.rs` merges candidates and resolves a name or explicit PID. `src/proc.rs` reads executable names and process start ticks. Names may also come from a window class or accessibility application name. | `resolves_one_instance_and_refuses_ambiguity` and `parses_start_time_even_with_odd_command_names` cover duplicate targets and process metadata. |
| X11 capture | `src/x11.rs` enumerates screens and captures the root or selected window pixmaps. `src/windows.rs` filters ownership. `PaintTracker` waits for damage coverage after mapping or resizing a window before including it. | `a_window_counts_only_after_damage_covers_it_and_again_after_map_or_resize` and `no_frame_is_sent_after_a_resize_right_after_tracking` cover transient geometry. A private frame may be withheld until repaint. |
| Pixel pipeline | `src/pixels.rs` converts different layouts and strides to RGB. `Canvas` pastes windows over a black image, scales the output and encodes JPEG. | Inline tests include `common_layouts_ignore_alpha_and_padding_between_rows` and `packed_bgr_keeps_its_three_byte_pixels`. |
| Wayland capture | `src/portal_dbus.rs` negotiates the ScreenCast portal. `src/pw.rs` supplies PipeWire frames. `src/portal.rs` maps stream bounds and waits for a usable first frame, falling back to frame dimensions if the portal omits the size. | `first_frame_wait_times_out_with_a_clear_error` and `kde_window_stream_without_a_size_gets_its_window_from_the_first_frame` exercise simulated conditions. The portal relies on the user's chosen window and does not establish that window's PID. The upstream README records a runtime validation gap for Wayland. |
| Read native controls | `src/atspi_dbus.rs` supplies a D-Bus source. `src/atspi.rs` walks the bound application's AT-SPI tree, normalizes roles and geometry and skips protected and hidden subtrees. `src/ax.rs` rechecks the object and dispatches an appropriate action. | `acts_on_the_listed_object_and_refuses_stale_ones` and `protected_text_is_never_listed` cover identity and privacy. Full-screen sessions lack a bound app for this path. |
| Dispatch and stop | `src/input.rs` limits background mode to element operations. `src/keysyms.rs` maps keys and buttons. X11 has an XTest input backend and XInput2 monitoring. The Wayland backend uses RemoteDesktop and a GlobalShortcuts stop action. `src/monitor.rs` checks whether a shortcut was actually assigned. | `background_never_posts_coordinates` and `disclosure_platform_and_the_stop_monitor_rule` show why merely supporting a low-level input API does not enable all modes. |
| Integration and distribution | `scripts/e2e.sh` sets up Xvfb, AT-SPI and GTK fixtures under `fixtures/gtk_fixture.py`. `tests/xvfb_e2e.rs` exercises a target and an overlapping unrelated app on a virtual X display. `packaging/build-appimage.sh` packages the client and brain with `packaging/AppRun`. | `xvfb_end_to_end` is a Linux-only opt-in test. Virtual X11 coverage leaves physical displays, real user intervention and Wayland sessions to be checked independently. |

## Follow-up measurements for Canopy

1. Repeat one requested action with an identical label on two controls. Capture how often Canopy refuses ambiguity and how many wrong-target writes occur. A matching frame alone cannot prove the desired object survived a refresh.
2. Run a lookup, interrupt during a wait, then retry with another query. Check that the first run created no file, that no stale page result reached the second run and that the second draft contains the second source URL.
3. Compare private control inspection with an unrelated window in front, a minimized target and a newly launched process using the same app name. Record which observations were unavailable and whether the target changed.
4. Separate first visible feedback, first action attempt, first OS acknowledgement and first verified state change. For any comparison, report which clocks the build measured. Keep rejected, interrupted and unsupported requests in the denominator.
