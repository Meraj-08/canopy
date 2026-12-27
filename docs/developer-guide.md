# Where to change Canopy

Start at [LiveSessionController](../Sources/Canopy/LiveSessionController.swift) for Mac session state and [server.py](../brain/src/canopy_brain/server.py) for Brain events. Check the [wire schema](../protocol/canopy-protocol.v2.json) and both consumers when changing a payload. For watch-only hints, start with [PipWatchController.startBackground](../Sources/Canopy/PipWatch.swift) and `PipWatchTests`.

## Six paths to reuse

From the repository root with the project environment active, substitute a Python module for `test_lesson` or a Swift suite for `PhotoshopLessonTests`. Run both sides of a changed contract.

```sh
PYTHONPATH=brain/src:brain/tests python3 -B -m unittest test_lesson
swift test -j 1 --no-parallel --filter PhotoshopLessonTests
```

| Change | Start here and preserve this behavior | Focused tests |
| --- | --- | --- |
| Teaching and handoff | [Lesson.turn and press](../brain/src/canopy_brain/lesson.py) and [PhotoshopLesson.observe](../Sources/Canopy/PhotoshopLesson.swift) share the [lesson contract](photoshop-lesson.md). Accept typed handoff only while waiting for a click. Only verified completion may proceed without a cue. Recheck the same document and control at a newer generation after approval. Inspect uncertain effects before any further action. | `test_lesson`, `PhotoshopLessonTests` |
| Speech selection | [Artifact checks](../Sources/CanopySpeech/LocalASRAdapter.swift) verify local files only. Trace [route.validate and VerifiedWhisper](../brain/src/canopy_brain/audio/route.py) before advertising a runnable recognizer. Keep [WAV experiments](local-asr.md) isolated. | `LocalASRCatalogTests`, `test_voice_route` |
| Speech boundaries | [AdaptiveVAD](../brain/src/canopy_brain/audio/vad.py) defaults to 20 ms frames at 24 kHz. Replay identical PCM through both detectors and compare missed starts, false interruptions and trailing silence. | `test_audio_pipeline` |
| Planner transport | [OpenAICompatibleAdapter](../brain/src/canopy_brain/providers.py) already handles streaming. Exercise malformed chunks and unexpected tool calls before adding a [route](../brain/src/canopy_brain/provider_routes.py). Keep [vision readiness](../Sources/CanopyBrainClient/ProviderReadiness.swift) separate from text availability. | `test_provider_streaming`, `test_provider_routes` |
| Pointing | [TargetResolver.find](../brain/src/canopy_brain/pointer/grounding.py) prefers Accessibility controls. Clear bindings on scope changes. [PointerResult](../brain/src/canopy_brain/pointer/dexter.py) refuses to turn bare coordinates into commands. | `test_verified_target`, `test_realtime_and_pointer` |
| Browser lookup | [VideoResult.swift](../Sources/CanopyBrowser/VideoResult.swift) and the [lookup sheet](../Sources/CanopyBrowser/VideoLookupView.swift) bind review to a navigation. Reject duplicate matches and require fresh review after replacement even at the same URL. | `VideoResultTests` |

For integration runs see the [Makefile](../Makefile) and [Swift wrapper](../scripts/test.sh). Record the tested commit, fixture, first failure and retry separately. When a contract moves, change its row and regression test together.

### When Swift CI stops after one observation

In [this macOS run](https://github.com/Meraj-08/canopy/actions/runs/50769389873/job/156668018398), two [engine probes](../Tests/CanopyEngineTests/EngineTests.swift) finished after 12.96 seconds with one observation each. Check the first blocked event against the [goal deadline](../Sources/CanopyEngine/Engine.swift) before debugging downstream action counts. The [offline HUD test](../Tests/CanopyTests/LiveSessionRuntimeTests.swift) separately reached its 15-second wait with a request still running. A shared cause remains unconfirmed.

The [macOS workflow](../.github/workflows/ci.yml) runs its tests serially. Keep the goal deadlines intact. With the Brain environment active, isolate the failing cases, then compare with the full suite. Without the Python executable the HUD test skips.

```sh
export PYTHONPATH=brain/src
export CANOPY_TEST_BRAIN_PYTHON="$(python3 -c 'import sys; print(sys.executable)')"
swift test -j 1 --no-parallel --filter EngineTests
swift test -j 1 --no-parallel --filter authenticatedOfflineHUDRoundTrip
swift test -j 1 --no-parallel
```

## Decisions that still need evidence

* **Speech accuracy.** The [Hindi baseline](acceptance.md) matched 3 of 6 generated clips with a constrained vocabulary. Keep wrong plausible suggestions in the score. The [human trial checklist](voice-real-mac-v14.md) calls for first attempts across speakers and pinned model identities.
* **Browser reliability.** The [desktop benchmark](../benchmarks/desktop-2026-12-17.json) includes an uncertain train lookup followed by a successful round. The cause remains unknown. Separately, [WebKit fixtures](browser-qualification.md) leave live YouTube title and ID verification open.
* **Lesson completion.** A protocol pass cannot establish Photoshop exposes the expected controls. Require an observed transition on the same disposable document and a stop test before claiming native success.

## Upstream choices

These are source checks. Before shipping, pin the release, verify the actual artifact and its notices, and record any conversion and model terms separately. A repository license alone cannot establish redistribution rights for downloads or hosted services.

| Candidate and upstream terms | Smallest useful experiment and maintenance cost |
| --- | --- |
| [whisper.cpp](https://github.com/ggml-org/whisper.cpp) and [OpenAI Whisper weights](https://github.com/openai/whisper) both MIT | Keep the [verified Base path](whisper-model.md) as control. Recheck helper signing and model hashes on upgrades. |
| [FluidAudio](https://github.com/FluidInference/FluidAudio) Apache-2.0. [NVIDIA Parakeet v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) and [Core ML conversion](https://huggingface.co/FluidInference/parakeet-tdt-0.6b-v3-coreml) CC BY 4.0 | Its [manifest](https://raw.githubusercontent.com/FluidInference/FluidAudio/main/Package.swift) matches [Swift 6.0 and macOS 14](../Package.swift). Compare English WAV latency and errors on Apple silicon first. Budget for Core ML caches and retain model attribution and change notices. |
| [Silero VAD](https://github.com/snakers4/silero-vad) MIT | The [ONNX wrapper](https://raw.githubusercontent.com/snakers4/silero-vad/master/src/silero_vad/utils_vad.py) expects 512 samples at 16 kHz or 256 at 8 kHz. Resample and buffer across frames, reset state between sessions and include runtime size in the comparison. |
| [llama.cpp](https://github.com/ggml-org/llama.cpp) and [MLX Swift LM](https://github.com/ml-explore/mlx-swift-lm) MIT. Example [Qwen2.5-VL 7B Instruct](https://huggingface.co/Qwen/Qwen2.5-VL-7B-Instruct) Apache-2.0 | Try a loopback llama server against the streaming tests first. Check image support, process shutdown and GGUF provenance. Embedded MLX avoids server lifecycle work but its [manifest](https://raw.githubusercontent.com/ml-explore/mlx-swift-lm/main/Package.swift) requires Swift 6.2. Check each quantization independently. |
| [Playwright](https://github.com/microsoft/playwright) Apache-2.0 | Add a separate fixture runner only for cross-engine failures. Pin browser builds and check their terms separately. Keep native WebKit navigation tests for app permissions. |
| [Steelman Labs Dexter](https://github.com/Steelman-Labs/dexter) and [Dexter-1 0.8B](https://huggingface.co/SteelmanLabs/Dexter-1-0.8B) Apache-2.0 | Likely match by name. The configured server identity and compatibility with Canopy's JSON WebSocket messages remain unverified. Test recorded responses offline. Upstream warns of MLX gesture latency. Keep visual predictions Guide-only. |
| [Freefall](https://github.com/walidboulanouar/freefall) MIT | Use the [pinned routine analysis](freefall-python.md) to design changed-label and missing-acknowledgement fixtures. Provider and pointer services need independent checks. |
| [OrchestratorInc agent-orchestrator](https://github.com/OrchestratorInc/agent-orchestrator) Apache-2.0 | Use isolated worktrees and one combined test owner. Record base and head SHAs to catch integration drift. This identification covers the public repository only. Desktop distribution and third-party agent terms remain outside this check. |

Canopy’s earlier setup screens adapted Freefall’s SwiftUI layout and illustrations.
The [current introduction](../Sources/Canopy/Onboarding/OnboardingFlow.swift) replaced
those screens. The legacy [setup model](../Sources/CanopyBrainClient/FirstRunSetupModel.swift)
still shares the five-page sequence and skip rules from
[Freefall 8fc22dd](https://github.com/walidboulanouar/freefall/blob/8fc22dd/app/Sources/FreefallCore/Onboarding.swift).
Keep the [third-party notices](../Resources/ThirdPartyNotices.txt) and the About fallback in sync.

## Background Watch

Focus the intended window, choose **Watch progress** or type a request, then confirm
**Start watching**. Try “tell me when the upload finishes”, “जब अपलोड पूरा हो जाए तो बताना”
or “jab upload complete ho jaye toh bata dena”. The local grammar supports export,
download, build, upload and render. It requires a running native English status label
before a result. Logs, a percentage alone, cancellation and arbitrary conditions do
not establish completion.

Watch pins the launch, AX window, on-screen window number, document when present
and status control lineage. It ends on loss of scope, a conflicting Canopy mutation
or after ten minutes. An app that silently reuses every identifier and control without
an observable transition cannot be distinguished. Qualify each app separately.

The optional Apple Natural Language check is local to one watch. Only a changed
whole label like “Upload has finished” can spend the single check after a safe scan.
The tagger receives a fixed sentence containing the recognized verb. There is no
pixel capture or network route. Stop watching leaves the draft alone. Hiding Canopy,
global Stop and double Escape revoke Watch.

To measure idle scheduling alone on a free Mac, run
`CANOPY_WATCH_COST=1 swift test -Xswiftc -plugin-path -Xswiftc "$(xcode-select -p)/usr/lib/swift/host/plugins/testing" --filter idleWatchCost`.

`WatchReplayTests` runs the real Watch controller against jobs whose start and end
are known, on a virtual clock. It fails on a false alarm, a silent miss or a late
alert, and bounds how often an unchanged job is checked. It uses made-up readings,
so it says nothing about how well real apps label their jobs. For real trials,
`scripts/check-act-guide-watch.py` reports missed alerts, false alarms, checks per
minute and CPU share, and keeps unmeasured values apart from zero. In the app,
**Settings → Advanced → View activity** shows how watches ended and how long the
checks took. Canopy cannot know on its own that it missed a job, so watches that
lost track or ran out of time are listed instead.
The injected reader excludes AX and WindowServer costs. Process wakeups include test
runner activity. This fixture does not qualify any live application.

## Background queue in Workspace

With Input Monitoring enabled and pointer use off, choose Act and use **+ → Queue draft in background** for each app. The picker lists windows with a verified action in this conversation. Queue one change per app, up to eight apps, then choose **Run in order** with an empty composer. A queued `Type Blue sky` also offers **Repeat verified text in…** for another app. This works with single-line `Type` requests of up to 200 Unicode scalars. Review the exact edit separately in each destination.

Each step uses a fresh authenticated `background.scoped.v1` connection, a separate writer grant, and the existing native permit checks. Only the selected draft reaches its app. Repeating an edit passes the original literal after native verification. It never copies selections, screen text, replies, approvals, or app notes between steps. The queue accepts window placement, control presses, scrolling and reviewed edits. It does not activate apps or use the clipboard.

Using an active or waiting app, changing its target, declining an edit, losing the writer, or an uncertain result stops the queue. **Stop queue** and double Escape discard the remaining requests. A completed effect stays in place. Pending steps are memory-only and cannot be resumed or replayed after an interruption. The normal writer journal still fences unresolved changes.

Offline coverage uses isolated app adapters in `BackgroundScheduleTests`, synthetic input in `WorkingBehindTests`, and authenticated in-memory sockets in `test_scoped_background`.

## Cross-app workflows and manual Guide packs

The declarative workflow catalog includes Mail and Gmail quote-table previews for Excel, Numbers, and Sheets. It also covers reading a date reference from Mail, Gmail, or Notes, checking the calendar in the source time zone, and previewing the event. Spreadsheet and event saves require explicit approval even with automatic continuation enabled. Mail workflows preview the invitation from the saved event and pause again before sending it. The runner takes its app operations from an injected executor. The offline fixtures supply synthetic inboxes, quotes, and event readbacks.

With a supported window focused, start a Guide lesson with “Teach me to add a text box in PowerPoint,” “Teach me to add a text box in Keynote,” or “Walk me through this unfamiliar form field.” The slide pack looks for Insert and Text Box in PowerPoint or the Text toolbar control in Keynote, then checks for a focused text box. The form pack uses a uniquely labeled field in Safari or Chrome and checks that the same field receives focus. Guide uses these cues on complete accessibility scans in the original window. Both packs leave interaction and typing to the user.

Run the focused offline tests from the repository root with the Python environment active.

```sh
PYTHONPATH=brain/src:brain/tests python3 -m unittest test_cross_app_workflows test_workflow_replay test_manual_lessons test_adaptive_lesson test_lesson
swift test --filter 'ManualGuideTests|AdaptiveLessonTests|PhotoshopLessonTests|WorkflowPlanTests'
```

The voice fixtures cover layer rename, tool selection, timeline zoom and export, IDE build and test, and Terminal dependency readback. They use final transcripts and synthetic observations. They do not launch apps, access accounts, run build commands, or create exports.
