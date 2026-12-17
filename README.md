# Canopy

Canopy is a native Mac prototype for reviewed desktop commands, a webcam hand game, poster creation and a controlled note-opening demo. It validates up to five steps using a built-in grammar. An optional planner can propose a supported sequence for review. It cannot interpret arbitrary desktop requests or operate arbitrary controls in other apps.

## Try the desktop

Enter a command or record a short phrase, check the proposed steps and choose **Run steps**. Voice input never starts an action automatically. Stop from the leaf menu while another app is in front.

| Try | Expected behavior |
| --- | --- |
| Open Calculator | Verify the frontmost app by bundle ID and process |
| कैलकुलेटर खोलो | Same action in Hindi |
| Chrome kholo | Open Google Chrome if installed |
| Open TextEdit left and Safari right | Place the two windows on the main display and verify their frames |
| Move it to the left | Use the previous successfully opened app |
| सफारी खोलो और इसे बाएं रखो | Open Safari and move its focused window |
| Open web workspace | Show the four-pane web board |
| Move Notes bottom right | Snap to a quadrant on the selected display |
| Minimize Chrome | Minimize the focused window of a running app |
| Freeform left and Photo Booth right | Arrange two apps. Photo Booth can activate its own camera. |
| Play rock paper scissors | Open Hand game, then enable the camera explicitly |
| पोस्टर बनाओ | Open Poster studio |

Supported apps include Calculator, TextEdit, Preview, Safari, Finder, Notes, Google Chrome, Calendar, Photos, Maps, Chess, Clock, Music, Freeform, Photo Booth, Photoshop and ChatGPT. Opening an app does not guarantee it has an open document. Placement requires a standard, resizable focused window. A dialog or unsupported size can prevent completion. The app may partially move before verification fails. Stop prevents remaining steps but cannot recall a native action already sent.

## Compose a workflow

In **Desktop → Compose**, enter one command per line. Review the expanded list, choose **Use workflow**, then **Run steps**. The entire workflow must compile before the first action. Up to five goals can run together.

```text
कैलकुलेटर खोलो
Find trains from Bengaluru to Mysore
Save result to TextEdit
Inspect TextEdit
```

In the example above the save consumes the immediately preceding web lookup. Canopy reads matching values from the page and writes them with the URL to a new file under `~/Library/Application Support/Canopy/Drafts`. Sites may require a manual check. Review the page if a lookup stops. A stopped run can leave a created draft behind.

**Inspect** only reads the named foreground app. For example, use `Open Calculator` followed by `Inspect it`. With Accessibility enabled Canopy checks the focused window. Otherwise it reports the first visible normal window for that process after three consistent samples. Window position and size are in points. The clock button shows timings for up to 20 recent runs in memory.

### Check a plan before running

**Check steps** opens a read-only review. It checks installed and running apps, expected foreground focus and Accessibility availability, then lists which steps can create files or contact a website. Refresh after changing permissions. The review does not activate apps, request access, write files or fetch pages. Availability can change between review and delivery, so the engine repeats target checks during execution.

The clock button shows elapsed time and a diagnostic category for a failed run, when available. For example, `webHumanCheck` requires attention in Web, `webTargetChanged` indicates a different navigation or pane, and `webNoEvidence` means the expected result did not appear within the lookup budget. These codes do not store page text, queries or URLs.

Run `dist/Canopy.app/Contents/MacOS/Canopy --preflight-test` to verify the dry check followed by a real Calculator, TextEdit and Preview workflow. It creates a draft and a PDF. For local planner integration, `python3 scripts/check-planner.py` uses two temporary loopback servers on ports 11434 and 1234. The test needs both ports free. The test checks proposal review, malformed plans and a fixed Calculator workflow. It does not measure model inference quality.

### Guide, placement preview and history

Review a single **Open Calculator** or **Inspect Calculator** command, bring Calculator forward, then choose **Guide to Calculator** from the leaf menu. Canopy points at the visible window for up to six seconds and clears the cursor if the window moves or another app takes focus. **Guide** in the Desktop review lets you enable system speech and choose Hindi. Stop is available in the leaf menu.

**Check steps** shows a placement diagram when the plan moves or resizes a window. It uses the usable area of the selected display. The diagram describes the requested frame. macOS and the target app may clamp the final window size.

Open **Recent run timings** and enable **Keep run timings on this Mac** to retain up to 20 receipts across launches. The archive records timing, outcome, diagnostic category and counts in an owner-only file. Existing session receipts stay visible when you clear the disk archive. Turning off recording stops future saves.

### Save and reuse a routine

In **Compose**, choose **Examples → Reusable draft**, give it a name and choose **Save locally**. Load it from **Saved**, enter the value for `{{input}}`, review the expanded steps and choose **Use workflow**. Loading never executes actions. A value can fill multiple draft and search fields. Canopy rejects line breaks and substitutions that introduce extra actions.

The library stores up to 40 self-contained workflows, each up to 8 KiB. Names must be unique. Commands are saved as plain text in `~/Library/Application Support/Canopy/Routines/routines.json` with owner-only file permissions. Avoid storing secrets. The placeholder value stays outside this file. Removing a routine keeps its previous outputs.

Run `dist/Canopy.app/Contents/MacOS/Canopy --routine-test` to test a separate temporary library. This opens a real TextEdit draft containing a Hindi greeting and command-like text, inspects the window, then activates Calculator.

### Read and export documents

Use **Desktop → Compose** for these examples. Each row is a separate workflow. Enter each step on its own line.

| Workflow | Steps |
| --- | --- |
| Bilingual PDF | `Create PDF: नमस्ते · Hello` → `Inspect Preview` |
| Export a fresh draft | `Draft in TextEdit: Trip notes` → `Save result as PDF` |
| Export a route lookup | `Find trains from Bengaluru to Mysore` → `Save result as PDF` |
| Copy visible document text | `Open Preview` → `Read Preview` → `Save result to TextEdit` |

PDF export creates an owner-only file under `~/Library/Application Support/Canopy/Exports`. Canopy checks the page count, reopens the file and requests Preview delivery. An existing file is never overwritten. A draft export requires the original Canopy-created file to match its verified contents. Export accepts up to 64 KiB of source text and 128 pages.

Reading a window requires macOS Accessibility permission, a focused standard document window and a supported visible text range. Preview requires a PDF page ancestor. Scanned images, sidebars and protected fields are excluded. The excerpt is limited to 2,048 UTF-16 units. **Document text** shows the excerpt locally and lets you clear it. The next desktop run clears it automatically. It cannot become a command. Only a reviewed save directly after the read can use the excerpt. The original document is untouched.

Run `dist/Canopy.app/Contents/MacOS/Canopy --document-test` to create a private bilingual TextEdit draft, export it to Preview and check selectable PDF text. Without Accessibility the test also checks that a denied read stops the following save.

### Reproduce the app benchmark

After building, leave the Mac idle while the test brings apps forward. Each round opens Calculator, checks that a wrong-target inspection stops before a write, and creates a Hindi TextEdit draft. Adding `--include-trains` loads ixigo and creates a second draft per round. One round runs by default. The maximum is ten.

```sh
dist/Canopy.app/Contents/MacOS/Canopy --workflow-test --rounds 3 --include-trains > /tmp/canopy-report.json
```

Exit status 0 means all scenarios matched. The JSON report includes per-step timings, attempts and aggregate rows. A failed precondition halts the remaining work. Unattempted checks stay in the denominator with missing receipts. Percentiles use nearest rank over unique passing runs. The wrong-target scenario expects a block with zero actions. Its time measures rejection latency. Run timings exclude speech recognition and review.

## Web and local planning

In **Web**, open the route, music and weather links individually. The fourth pane holds local scratch notes. Expand the board for more room, or focus a single pane to access zoom, search and URL notes. YouTube starts with the requested finale search. Trains opens the Bengaluru–Mysore listing on ixigo. Sites receive normal web requests when you navigate. This is a separate ephemeral WebKit session with no access to your Chrome profile.

**Read values** examines the current page title and up to 50,000 characters of page text locally. It reports matching temperatures, route durations, view counts or a route-specific train count. Values may include alternatives and are not independently verified. Check the source before relying on them. A detected human challenge requires manual completion. A site may render a challenge that cannot be identified by title or URL.

**Local planner** submits only your request and the supported command vocabulary to an existing Ollama or LM Studio server on loopback. Enter an installed model name. The app does not install or start a server and does not send screenshots. Confirm how the server handles data. Unsupported model responses fail validation. All proposed steps must be reviewed and run separately.

See the [Freefall engineering reference](docs/freefall.md), [competitor audit](docs/benchmark.md) and [acceptance results](docs/acceptance.md) for scope and outstanding tests.

## Build and test

Use macOS 14 or later, a Swift 6 toolchain and a logged-in desktop session.

```sh
./scripts/test.sh
./scripts/bundle.sh
./scripts/smoke.sh
open dist/Canopy.app
```

Keep the ad hoc signed Canopy and FieldNotes apps together. A rebuild may require granting Accessibility permission again. The smoke test opens native UI and verifies the Field Notes controls and Canopy demo. To test real apps, run the following separately. It activates Calculator and TextEdit and navigates both creative workspaces. With Accessibility enabled, it creates a temporary TextEdit document and checks left, right, center and quadrant placement. Leave the test window in front until the check finishes.

```sh
open -n -W --stdout "$PWD/dist/desktop.log" --stderr "$PWD/dist/desktop-errors.log" dist/Canopy.app --args --desktop-test
cat dist/desktop.log
```

To also test Apple Vision with generated artwork and load the public ixigo page in WebKit, run `CANOPY_VISION_TEST=1 CANOPY_WEB_SMOKE=1 ./scripts/test.sh`. The latter requires an internet connection and can fail if the site changes or requests verification.

## Voice and privacy

The English (India), English (US) and Hindi options use Apple Speech where supported. Online audio processing requires explicit opt-in. Voice clips are limited to 30 seconds and temporary audio is removed when processing completes or is cancelled. A local Whisper installation takes priority for offline Hindi. The constrained Hindi decoder proposes likely commands and can misrecognize words or guess the wrong app. Review and correct every suggestion.

To include local Hindi support in a fresh build, use a trusted [whisper.cpp v1.7.6 checkout](https://github.com/ggml-org/whisper.cpp/tree/v1.7.6) and its multilingual base model. CMake is required. The model is about 142 MiB. The build checks the upstream digest and includes the local executable, model and license. Neither binary is tracked in this repository.

```sh
export CANOPY_WHISPER_DIR="$HOME/Coding/whisper.cpp"
git clone --branch v1.7.6 --depth 1 https://github.com/ggml-org/whisper.cpp.git "$CANOPY_WHISPER_DIR"
cmake -S "$CANOPY_WHISPER_DIR" -B "$CANOPY_WHISPER_DIR/build" -DBUILD_SHARED_LIBS=OFF -DGGML_METAL=OFF
cmake --build "$CANOPY_WHISPER_DIR/build" --target whisper-cli -j 4
curl -fL -C - https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-base.bin -o "$CANOPY_WHISPER_DIR/ggml-base.bin"
./scripts/bundle.sh
./scripts/check-hindi.sh
```

The last command requires ffmpeg and the macOS Lekha voice. It synthesizes six commands and exits nonzero for any mismatch. This is a speech-quality evaluation separate from the deterministic unit tests. You can choose another compatible multilingual GGML model in the app.

## Camera and poster

**Hand game** uses Apple Vision locally. Enable the camera, hold one hand facing the camera to count extended fingers and select Play round. The move appears as a large emoji on Go. Canopy chooses before the countdown. Unstable poses yield no score. Leaving the workspace or switching apps stops the camera. Camera frames are not saved.

**Poster** starts with an original illustration. Import a subject or explicitly select a permitted screen region for local Vision cutout. Capture requires screen recording access. Retake replaces the subject. Adjust position and scale, add a background, enable split lighting and set two lines of type with an installed font and adjustable spacing. Save PNG produces a verified 1,200 × 1,800 image. Export Photoshop project creates a new folder with Artwork.png and Create Poster.jsx. In Photoshop choose File → Scripts → Browse and select the script. This creates a new document with artwork, optional transparent subject and lighting layers, and editable text. Keep all PNG files next to the script. Inspect and save it yourself. Canopy does not drive the Photoshop toolbar or save over an existing document.

## Field Notes

Select the Field Notes tab. The independent cursor highlights supported note controls and previews desktop placement destinations. No model or permission is needed for Local demo.

1. Leave **Local demo** selected. Run **Open Atlas** in Guide. The cursor points to Atlas and Birch remains selected.
2. Switch to Preview to see the proposed control and verification check.
3. Choose Foreground Assist and Run. The selection should change to Atlas and the receipt should show its ID.
4. Try **Open Harbor** with the no-effect toggle enabled. The verifier should report an incomplete action without retrying. Disable the toggle and press Stop during the cursor preview to cancel.
5. Use **Open Birch** to return to the original note.

## Native fixture

Select **Field Notes app** for a separate AppKit process. This path needs macOS Accessibility permission for Canopy. Grant it only if you want to test this path. Rebuilds may require reauthorizing an ad hoc signature. Field Notes becomes the foreground app. The leaf menu offers Stop and Show Canopy.

- Switch apps during the targeting interval. No new press should occur after cancellation. An already dispatched call can still complete.
- Enable duplicate titles in Field Notes and request Atlas. Canopy should report ambiguity without pressing either button.
- Reset, enable no-op, and request Atlas. The old selection should remain. Verify that Canopy reports incomplete.
- Move the physical pointer during a run. The overlay should neither move the pointer nor intercept clicks. Repeat on a second display and with Reduce Motion.

These are manual acceptance checks. The native fixture self-test invokes AppKit controls inside Field Notes. It does not validate cross-process AX access.

## Scope and data

The Field Notes adapter supports three fixture notes. Foreground Assist requests a single semantic press. There is no global mouse or keyboard fallback. The demo updates an in-memory selection. The native adapter checks the sibling app URL, bundle ID, process, focused window and current control. This is a development fixture, not a production code-signing trust policy.

The Field Notes coordinator records action UUIDs, creation times and outcome codes in `~/Library/Application Support/Canopy/actions.sqlite`. Unresolved writes are counted on launch and never replayed. No transcript, note contents or screenshots are stored in the journal. Quit Canopy before deleting its local data.

See [implementation notes](docs/architecture.md) for boundaries and remaining qualification work.

For read-only Accessibility, Screen Recording and Microphone status, use Preview
or run the bundled executable with `--permissions`. See the
[signed-upgrade check](docs/permission-preflight.md) for the optional signing identity.
