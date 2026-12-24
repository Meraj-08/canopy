# Canopy Help

Canopy (with its assistant, **Pip**) helps you get everyday jobs done in your Mac apps using plain requests in English, Hindi, or Hinglish.

## Three ways Pip works

- **Act** (default): Pip performs steps in your Mac apps. Reversible steps happen directly; anything that sends, deletes, pays, uses a password, or looks uncertain asks you first.
- **Guide**: Pip highlights one control at a time and explains what to do next without clicking or typing for you.
- **Watch**: Pip watches status text inside one open window on your Mac (for example an export, download, upload, render, or build) for up to 10 minutes and tells you when it finishes or fails.

## Stopping Pip

- Press **Escape** twice at any time to stop the active task.
- Click **Stop** in Pip's panel or the menu bar popover.
- Move your mouse or press a key to take back control.

## What works without an AI model

You can use direct commands on your Mac with no model connected and nothing sent online:

- Open installed apps (for example, `open Safari` or `Safari kholo`).
- Arrange windows (for example, `put Notes on the left`, `maximize Safari`, `minimize Preview`).
- Scroll (`scroll down`, `keep scrolling`).
- Type exact words (`type Hello`) — Pip still asks before typing in shared places where others may see it.

## Connecting a model and privacy

- **On this Mac (free):** Use Ollama or LM Studio on this Mac so requests stay on loopback (`127.0.0.1`).
- **API keys or connected plans:** Choose an online model in **Settings > Model** when you want cloud assistance. Turn on **Keep everything on this Mac** in **Settings > Privacy** to block remote models at any time.
- See [docs/privacy.md](privacy.md) for the exact breakdown of what leaves your Mac per feature.

## macOS permissions

Canopy asks only for the permissions a feature needs:

- **Accessibility:** Required so Pip can read button names, click, and type in apps you allow.
- **Screen Recording:** Needed only when you turn on window sharing for tasks that require looking at a window.
- **Microphone and Speech Recognition:** Requested only when you click the microphone and choose voice typing.
- **Input Monitoring:** Requested only if needed to detect takeover or double-Escape stops.

You can manage permissions anytime in **System Settings > Privacy & Security**.

## Updates, source code, and removing Canopy

- **Updates:** Canopy never checks for or installs updates automatically. When you click **Check for updates**, Canopy checks the latest release on GitHub (`https://github.com/Meraj-08/canopy/releases`) and opens the release page in your browser if you choose.
- **Source & issues:** [github.com/Meraj-08/canopy](https://github.com/Meraj-08/canopy) · [Report a problem](https://github.com/Meraj-08/canopy/issues).
- **Remove data or uninstall:** Delete task history, app notes, or saved API keys separately in **Settings > Privacy**, or follow [docs/uninstall.md](uninstall.md) to remove all files, settings, Keychain entries, and macOS permissions.
