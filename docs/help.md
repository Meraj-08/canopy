# Canopy Help

Canopy (with its assistant, **Pip**) helps you get everyday jobs done in your Mac apps using plain requests in English, Hindi, or Hinglish.

## Three ways Pip works

- **Act** (default): Pip performs steps in your Mac apps. Reversible steps happen directly; anything that sends, deletes, pays, uses a password, or looks uncertain asks you first.
- **Guide**: Pip highlights one control at a time and explains what to do next without clicking or typing for you.
- **Watch**: Pip watches status text inside one open window on your Mac (for example an export, download, upload, render, or build) for up to 10 minutes and tells you when it finishes or fails.

## Stopping Pip

- Press **Escape** twice at any time to stop the active task.
- Click **Stop** in Pip's panel or the menu bar popover.
- A click, a scroll, or a key press takes over; slow pointer movement does not.

## What works without an AI model

You can use direct commands on your Mac with no model connected and nothing sent online:

- Open installed apps (for example, `open Safari` or `Safari kholo`).
- Arrange windows (for example, `put Notes on the left`, `maximize Safari`, `minimize Preview`).
- Scroll (`scroll down`, `keep scrolling`).
- Type exact words (`type Hello`) — Pip still asks before typing in shared places where others may see it.

## Correct or forget a saved fact

Open the conversation where you saved the fact and type its full text in quotes. For example, type `Change memory “I prefer amber” to “I prefer indigo”` or `Forget “I prefer amber”`. Pip needs exactly one match. For an enabled app note, focus the intended app and use `Change app note “old text” to “new text”` or `Forget app note “old text”`.

Check the scope and text in the preview. Within 90 seconds, type the unique confirmation phrase shown there or type `cancel memory change`. Changes are local and unavailable in Private or plan-only mode. Changing a conversation fact updates memory searches and summaries. The original task stays searchable in History until you delete it there.

## Connecting a model and privacy

- **On this Mac (free):** Use Ollama or LM Studio on this Mac so requests stay on this Mac.
- **API keys:** Choose an online model in **Settings > Intelligence** when you want cloud assistance. Turn on **Keep everything on this Mac** in **Settings > Privacy** to block remote models at any time.
- **Connected plans.** Codex and Antigravity require a supported CLI, sign-in and a reply from the selected model. For an expired session or another account, sign out in Settings → Intelligence → Your plans, then sign in again using the provider’s account picker. If a browser sign-in does not finish, Canopy asks about the account once more when you return to it. There is no Canopy account switcher. If the tool is unsupported, offline, over quota or cannot confirm access, resolve that issue before retrying. Canopy does not silently change a plan to a billed API key. Grok and Claude plan sign-in remain off. Connect an xAI or Anthropic API key instead, billed per use. Replace or remove it in Settings → Intelligence → API keys.
- **Claude Code or Grok Build sign-in.** If the browser page does not finish, choose **Cancel**, then **Sign in** again. If the app does not say whether it is signed in, Canopy changes nothing. Open the app to check. Being signed in there does not make a model ready in Canopy.
- See the Privacy guide for the exact breakdown of what leaves your Mac per feature.

## macOS permissions

Canopy asks only for the permissions a feature needs:

- **Accessibility:** Required so Pip can read button names, click, and type in apps you allow.
- **Lists and text:** Turn on text sharing for your model, and Pip can also read the rows of a list and the text you can see, and select a row by its name. If a window is too long to read in full, Pip cannot select a row in it.
- **Screen Recording:** Needed only when you turn on window sharing for tasks that require looking at a window.
- **Microphone and Speech Recognition:** Requested only when you click the microphone and choose voice typing.
- **Input Monitoring:** Requested only if needed to detect a click, scroll, key press, or double-Escape stop.

You can manage permissions anytime in **System Settings > Privacy & Security**.

## Updates, source code, and removing Canopy

- **Updates** are manual in this public preview: quit Canopy, then [check the new download and replace the app](../README.md#install). Your settings and history stay in place. Automatic updates need a future Developer ID signed release. There, in **Settings > General**, turn on **Install updates automatically** to check GitHub at most daily when Canopy becomes active and install verified stable updates after quitting. Turn it off before quitting to cancel. Local-only mode pauses updates. See [setup and recovery](setup.md#install-once-a-release-is-published).
- **Source & issues:** [github.com/Meraj-08/canopy](https://github.com/Meraj-08/canopy) · [Report a problem](https://github.com/Meraj-08/canopy/issues).
- **Remove data or uninstall:** Delete task history, app notes, or saved API keys separately in **Settings > Privacy**, or follow the Uninstall guide to remove all files, settings, Keychain entries, and macOS permissions.
