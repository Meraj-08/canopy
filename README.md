# Canopy

Canopy is a native Mac prototype for reviewed desktop commands, a webcam hand game, poster creation and a controlled note-opening demo. It uses a built-in command grammar with a maximum of five steps. It cannot interpret arbitrary desktop requests or operate arbitrary controls in other apps.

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
| Play rock paper scissors | Open Hand game, then enable the camera explicitly |
| पोस्टर बनाओ | Open Poster studio |

Supported apps include Calculator, TextEdit, Preview, Safari, Finder, Notes, Google Chrome, Calendar, Photos, Maps, Chess, Clock and Music. Opening an app does not guarantee it has an open document. Placement requires a standard, resizable focused window. A dialog or unsupported size can prevent completion. The app may partially move before verification fails. Stop prevents remaining steps but cannot recall a native action already sent.

## Build and test

Use macOS 14 or later, a Swift 6 toolchain and a logged-in desktop session.

```sh
./scripts/test.sh
./scripts/bundle.sh
./scripts/smoke.sh
open dist/Canopy.app
```

Keep the ad hoc signed Canopy and FieldNotes apps together. A rebuild may require granting Accessibility permission again. The smoke test opens native UI and verifies the Field Notes controls and Canopy demo. To test real apps, run the following separately. It activates Calculator and TextEdit and navigates both creative workspaces. With Accessibility enabled, it creates a temporary TextEdit document and verifies left, right and center placement. Leave the test window in front until the check finishes.

```sh
open -n -W --stdout "$PWD/dist/desktop.log" --stderr "$PWD/dist/desktop-errors.log" dist/Canopy.app --args --desktop-test
cat dist/desktop.log
```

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

**Hand game** uses Apple Vision locally. Enable the camera, hold one hand in frame and select Play round. Canopy chooses before the countdown. Unstable poses yield no score. Leaving the workspace or switching apps stops the camera. Camera frames are not saved.

**Poster** starts with an original illustration and accepts a local image and title. Save PNG produces a verified 1,200 × 1,800 image. Export Photoshop project creates a new folder with Artwork.png and Create Poster.jsx. In Photoshop choose File → Scripts → Browse and select the script. This creates a new document with artwork and three editable text layers. Inspect and save it yourself. Canopy does not drive the Photoshop toolbar or save over an existing document.

## Field Notes

Select the Field Notes tab. The independent cursor currently belongs to this workflow. No model or permission is needed for Local demo.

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
