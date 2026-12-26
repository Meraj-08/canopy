# Use Connected Canopy

Pip is Canopy’s compact control on the desktop. Click Pip or press **Control–Space** to expand the live command panel. If macOS reserves that shortcut, check **Shortcut** in the leaf menu for the active combination. To work in a larger window, choose **Open Workspace** from the panel or Dock menu. Use **Open live command panel** in the workspace to return to the panel.

## Give Pip a task and follow its progress

1. Allow Accessibility for Canopy in macOS. Bring a disposable document with enough text to scroll to the front and open Pip. **Act** is already chosen.
2. Type `scroll down` and press Return. The first time, Pip asks **Let Pip use your pointer and keyboard?** Choose **Allow** to go on. **Not now** starts nothing and keeps your text. Pip then works only inside the app you chose and does not ask again. You can allow the pointer later in Settings > Safety.
3. Follow progress in the panel or open **Workspace options → Task history**. A checked step has evidence for its effect. **Uncertain** means look at the app before trying again.

| Mode | What happens |
| --- | --- |
| **Act** | Pip does the task in your apps. This is the starting mode. It works only after you allow it to use your pointer and keyboard, and you can turn that off in **Settings → Safety**. |
| **Guide** | Points out supported controls for you to use. Pip never clicks or types. |
| **Watch** | Follows a visible export, download, upload, render or build and tells you when it ends. |

Canopy remembers whether you last chose Act or Guide. It never opens with a watch already running. Older history entries made in the former preview mode say **Preview only, nothing was changed**.

Two requests only plan and change nothing: one you send with **Review app notes…**, and one from a paired client when no app window is in front or Pip may not use your pointer yet. The paired request card says so before you approve it.

Use **Stop** or press **Esc** twice with the input monitor available. Stop cancels pending work. Inspect the target for actions that already took effect. Supported actions include named launch, window placement, accessible text updates, vertical scrolling, focus and selected presentation controls. Canopy requires review for supported proposed edits. Handle sends, payments and deletions yourself.

## Continue in the workspace

Choose **New Chat** or find an existing chat with **Search conversations**. Canopy replies in writing. For English or Hindi speech input, use **Voice input**, record, then choose **Review transcript**. Review and submit the resulting draft yourself. If it would overwrite a draft, choose **Replace draft** or **Keep draft**. Follow-ups from conversation history also return to the draft for review.

- **Task history** shows conversation-linked outcomes and step verification. A run left open when the app quits is marked **Interrupted** when history is loaded.
- **Saved receipts…** opens the separate timing and unresolved-effect archive with its own export and clear controls.
- **Browser lookup…** opens a private embedded YouTube lookup. **Search YouTube** sends search terms to the site. Review the unique exact-title result before choosing **Open reviewed result**. Live site compatibility requires separate qualification. See [Browser lookup qualification](browser-qualification.md).
- **Saved prompts…** loads text for review. **Claude Code…** is a separately configured external agent. Review any shared progress before handoff.

## Know what is saved and shared

Canopy saves conversation text, task summaries, status and step evidence on this Mac in `~/Library/Application Support/Canopy/Conversations/history.json`. History keeps up to 30 conversations with entries, 100 entries across conversations and 24 steps per entry. Older items can be removed as those limits are reached. Avoid putting secrets in goal text. History is a local file with restricted permissions.

Use **Workspace options → Start private mode…** for an in-memory chat. Leaving private mode discards that chat and its unsent draft. The selected planner and speech-to-text settings still apply. **Clear saved conversations…** clears local conversations and their task timelines. Use **Saved receipts…** to manage the separate archive. Clearing either store cannot recall data already sent to a provider.

A hosted planner may receive your request, sanitized Accessibility labels and an eligible window image when sharing is enabled. Live microphone input and **Share Window** are separate controls. Local speech-to-text (STT) keeps transcription local. Cloud planning can still send the resulting text, and a cloud transcription route may receive detected speech before wake-word filtering. Keep media off around sensitive material. Use the offline demo or recognized text commands with the demo route and media off for an offline trial. Web and external-agent integrations have their own network boundaries.

## Recover from a blocked run

Open **Workspace options → Diagnostics…** or **Settings → Diagnostics & data recipients…**. Check the current target, permissions and reported recipients. If a permission is missing, grant it to Canopy itself in macOS Privacy & Security. Bring the correct app forward before reopening the live command panel. Check the configured route and brain readiness if planning cannot start. **Copy support report** copies the displayed fields. It omits goals, replies, Accessibility content, private paths, credentials and media.

Updates are manual. Quit Canopy, keep a copy of the old app, and verify the replacement’s signature, bundle identity and runtime before installing it. Use a build with a bundled runtime for a clean-Mac install. Checkout builds still require their matching Python environment. If the signing identity changed, macOS may ask for permission again. Preview the new build before granting more access. Clean-Mac install and upgrade remain human qualification checks.

## Measure a qualification run

Record the build, OS, hardware, provider, route, mode, task fixture, final state, failures, wrong-target actions and side effects. Use separate fixture and human-app trial records for preview, activation, browser and interrupted tasks. Supply the recorded cost when available. An empty `side_effects` list means none were observed. Omission means the trial did not record them.

From the checkout with the Python environment active:

```sh
python scripts/run-qualification.py --sample-schema
python scripts/run-qualification.py --input trials.json
python scripts/run-qualification.py --input trials.json --measurement-only --format json
```

Anchor timings to the request or end of speech. Record first feedback, first acknowledged input when input actually lands, and verified completion when independently observed. A preview has no input acknowledgement. An interrupted run may have no completion. Keep missing events blank. The older `ack_ms` and `total_time_ms` fields measure different endpoints.

The measurement view adds separate fixture and human-app tables and reports evidence gaps. Its exit code indicates whether the input could be evaluated. Use ordinary qualification for the existing pass, fail or inconclusive verdict. Sample data illustrates the input shape. These tables do not publish a cross-product score.
