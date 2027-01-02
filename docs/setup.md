# Install, build, configure, and check Canopy

[Back to the Canopy README](../README.md)

<a id="install-once-a-release-is-published"></a>

## Install Canopy v0.1.1 Public Preview

On Apple silicon with macOS 14+, [download the 42.1 MB DMG](https://github.com/Meraj-08/canopy/releases/download/v0.1.1/Canopy-0.1.1-arm64-sky2-adhoc.dmg) and follow the [checksum and first-open instructions](../README.md#install) before opening it. This preview is ad-hoc signed only, without an Apple Developer ID signature or notarization. To update from v0.1.0, quit Canopy, drag the new copy to Applications and choose **Replace**. Settings and history stay in place. This preview can’t update itself. On Intel Macs, [build from source](#build-from-source).

## Future Developer ID releases

The installer and automatic updates below require a Developer ID signed and notarized release. They do not apply to the preview.

On **macOS 14+ (Apple silicon)**, start with a trusted copy of `install.sh`. Obtain the public ten-character Canopy Developer ID team ID from the maintainer through a trusted channel independent of the download and set `CANOPY_TEAM_ID` to it. Intel Macs need a matching Intel or universal image.

```sh
bash install.sh --team-id "${CANOPY_TEAM_ID:?Set the trusted public Canopy team ID}"
```

Open `~/Applications/Canopy.app`. No developer tools or administrator privileges are needed. Later runs of `bash install.sh` can use the verified installed team. The installer requires the same bundle ID, team and designated requirement to preserve permission identity. macOS controls the actual grants.

- Use `--version <tag>` for a specific newer version, including an explicit prerelease.
- Use `--install-dir <dir>` for a different writable folder.
- Use `--dry-run` to check for a matching asset without downloading or authenticating its contents.

In **Settings > General**, **Check for updates** lets you review a release. **Install updates automatically** is off by default. A writable Developer ID installation can check GitHub when Canopy opens or becomes active, at most once per day. When you quit, Canopy downloads and verifies a newer stable release, then installs it in place. Leave Canopy closed until the install finishes. Turning the switch off before quitting cancels the pending update. **Keep everything on this Mac** pauses checks and installation.

If an update fails, check free disk space and close other Canopy copies. Check again in Settings or run the installer from a trusted checkout for a detailed error. See [recovery](packaging.md#installer-and-update-recovery). Settings, history and login Keychain items stay in place.

## Build from source

From the repository root, set up Python 3.11 or newer. Installing dependencies can require network access. Once installed, all offline tests and doctor checks run without network calls.

```sh
python3 -m venv .venv
source .venv/bin/activate
python3 -m pip install httpx websockets
```

Build and verify the developer bundle on macOS 14+ with the Swift 6 toolchain:

```sh
./scripts/bundle.sh
./scripts/bundle.sh --verify-only --json
```

Run the offline verification suites from the repository root with `.venv` active:

```sh
PYTHONPATH=brain/src make test-brain
make test-swift
./scripts/bundle-test.sh
./scripts/dmg-test.sh
./scripts/install-test.sh
./scripts/bundle-install-upgrade-test.sh
```

> **Measured vs. unverified:** Passing the offline Swift, Python, and packaging suites verifies controlled fixtures and temporary-folder installs only. Clean-Mac installation from a notarized DMG, TCC permission persistence across upgrades on a clean Mac account, and live end-to-end tasks in the reworked app remain **unverified** until checked live with the user. See [Mac packaging](packaging.md#8-clean-mac-account-human-checklist-unverified-until-live-session).

## Environment & Preflight Checks

Run the read-only combined doctor before testing or packaging:

```sh
python3 scripts/canopy-doctor.py
```

`scripts/canopy-doctor.py`, `scripts/bundle.sh`, and `scripts/dmg.sh` report clear messages (without making network calls, reading Keychain secrets, or launching Canopy) for:

- **Missing bundled parts**: missing `Info.plist`, `Canopy` binary, `Canopy.icns`, `hindi.gbnf`, `ThirdPartyNotices.txt`, staged `brain/`, `python/bin/python3`, or `runtime-manifest.json` / `SHA256SUMS`.
- **Wrong processor type**: Mach-O executable or staged Python runtime architecture (`arm64` vs `x86_64`) that does not match the host Mac.
- **No internet**: offline checks report that direct Mac commands (`open Safari`, `scroll down`) and local models work without internet, while online models, manual update checks, and Whisper model downloads stop with an offline message when disconnected.
- **Low disk**: warns below 8 GB free and blocks packaging or doctor preflight below the required free-space threshold.

## Using Canopy on macOS

- **Direct commands (no model needed):** Simple commands such as `open Safari`, window placement, scrolling, and exact typing run locally on this Mac without sending anything off the machine.
- **Permissions:** Grant Accessibility (and Screen Recording if using window sharing) to `Canopy.app` in **System Settings > Privacy & Security**. Permissions granted to Terminal or an editor do not apply to `Canopy.app`. Ad-hoc rebuilds change the code signature CDHash and can require re-granting permissions; see [Mac packaging](packaging.md) for local signing identity options and prepared (off-by-default) Developer ID steps.
- **Plans and models.** In Settings → Intelligence, choose ChatGPT through Codex or Gemini through Antigravity. Choose **Sign in**. Canopy first asks the company about your account. If you are signed out, the provider’s own page opens in your browser, and Canopy updates when you finish. For ChatGPT, **Use a code instead** covers a browser that can’t return to this Mac. Cancel or try again at any time; each provider’s sign-in is separate. Read the usage notice and approve the displayed model to send a fixed test sentence. A sign-in alone does not verify a reply. Extra charges may apply and Canopy cannot check or cap them. For Gemini, Canopy asks Antigravity how much of your plan is left and stays off if it gets no answer, even when you are signed in. **Grok and Claude** connect with an API key instead and are billed per use: Canopy can’t see how much of a Grok plan is left, and Anthropic doesn’t let other apps sign in with a Claude plan. Choose **Connect API key** on their row. **Get a key** opens that company’s own page.
- **Other AI apps.** **Sign in to other AI apps** signs in your own installed Claude Code or Grok Build. Canopy asks the app whether it is signed in. Only if it says no, Canopy runs the app’s own command (`claude auth login` or `grok login --oauth`), which opens your browser and keeps the account. You can cancel, retry or check again. This does not connect a model to Canopy, and use in those apps follows that company’s plan or billing. To change accounts or sign out, use the app itself. Release builds leave Claude Code out unless built with `CANOPY_ENABLE_CLAUDE_CODE=1 scripts/bundle.sh`, for personal use, because distribution may need an [Anthropic commercial agreement](https://code.claude.com/docs/en/legal-and-compliance).
- **API keys.** Choose **Use an API key**, then choose a provider and model. xAI uses `grok-4.3` with its reasoning off, because xAI bills reasoning outside the output limit that Canopy’s spending check relies on. For a compatible server, enter its base URL, exact model ID and estimated input and output prices per million tokens. Use HTTPS. HTTP is allowed only for literal 127.0.0.1 or [::1]. Both price estimates are required for the spending check. Check the full destination before **Test and use**. A verified reply saves the key in login Keychain and selects that model. A failed test leaves your current configuration in place. Local models such as Ollama and LM Studio run on this Mac.
- **Stop at any time:** Click **Stop** or press **Escape** twice (with Input Monitoring allowed), or click/scroll/type to take over. Sending, deleting, paying, and password entry always ask.

To check local dispatch without controlling another app, run the offline dispatch test from the repository root:

```sh
CANOPY_TEST_BRAIN_PYTHON="$PWD/.venv/bin/python3" swift test --jobs 1 --filter AssistantDispatchTests
```

## Pair an agent over MCP

```sh
# Start Canopy MCP server over stdio
PYTHONPATH=brain/src python3 -m canopy_brain.cli mcp
```

Without pairing, the server lists no tools. Pairing lets an agent request a task for your review and check or cancel its own task. Observation (`canopy_observe`) is off by default and can be turned on for one paired agent at a time under **Settings → Advanced → Paired agent observation**, with a **Revoke** button. The permission belongs to one running process: if the agent restarts its MCP server, or another process uses the same token, it shows as off and needs approval again. Everything an agent reads is saved in History. Reading a window needs a second, separate choice. While that agent's task runs outside Drive, the command panel offers **Share this window…**, names the exact window and agent, and shares nothing until you choose **Share**. The agent then gets up to 12 control names as plain text, never a picture. Sharing ends when you choose **Stop sharing**, revoke the agent, change to another app or window, move, resize or rename the window, or when the task ends. It is refused for private windows and tasks, for windows with secret fields, and when everything is kept on this Mac. After a window has been read, typing in web pages and following links must ask you for the rest of that task; a paired task cannot show that question, so those steps are refused. During Drive any click counts as you taking over, so sharing isn't offered there.

For local pairing, generate a distinct random token for each host (for example, 32 random bytes encoded as hex). Give only that host the token via its stdio server's `CANOPY_MCP_TOKEN` environment variable. Launch the Mac app with `CANOPY_MCP_PAIRS` set to the comma-separated lowercase SHA-256 hex digests of the exact token strings, excluding any trailing newline. Remove a digest and restart the app to revoke access. Keep tokens out of tool arguments and logs.

Paired hosts submit `text` and a stable `request_id` through `canopy_run_task`. Canopy asks locally before running. Retry with identical text and ID to recover the same opaque `task_id`. Changing the text conflicts. Use `canopy_task_status` or `canopy_stop` with that task ID. Only the originating host can look up or cancel the task. Busy requests are never queued. After a restart, inspect unresolved work manually before requesting another occurrence.

### Register Canopy with coding agents

Preview the exact config diff for Claude Code, Codex, Cursor, OpenCode, Antigravity, or GitHub Copilot without editing any file:

```sh
PYTHONPATH=brain/src python3 -m canopy_brain.cli connect --dry-run
```

Apply changes (with timestamped backups saved first, changing only Canopy's own entry, safe to run twice):

```sh
PYTHONPATH=brain/src python3 -m canopy_brain.cli connect --yes
```

Pass `--agent <name>` (`claude-code`, `codex`, `cursor`, `opencode`, `antigravity`, `copilot`) to target one agent, or use `disconnect` with the same flags to remove only Canopy's entry. Each agent is registered with `--host <name>` so it keeps a separate private pairing token (`~/.config/canopy/<name>-mcp.token`, or `claude-mcp.token` for `claude-code`). Initialize each host with `scripts/claude-mcp.py --init --host <name>` and pass the comma-separated digests in `CANOPY_MCP_PAIRS`. The config stores only the launcher command — never a pairing token.

### Pair standalone Claude Code over stdio

Use this path when you run Claude Code yourself. It requires a trusted Canopy checkout, the virtual environment, and the built app from Quick Start. It does not start an ACP session, sign in, or access a hosted Claude service.

Quit any running Canopy instance. From the Canopy repository root, start the native owner with the digest printed by the launcher. Keep the terminal open.

```sh
root="$PWD"
digest="$("$root/.venv/bin/python3" -I "$root/scripts/claude-mcp.py" --init)" &&
  CANOPY_MCP_PAIRS="$digest" "$root/dist/Canopy.app/Contents/MacOS/Canopy"
```

In a second terminal at the same repository root, check for `"native": "available"`. Then register the server in the trusted project where you use Claude Code.

```sh
root="$PWD"
"$root/.venv/bin/python3" -I "$root/scripts/claude-mcp.py" --status
claude mcp add --scope local --transport stdio canopy -- "$root/.venv/bin/python3" -I "$root/scripts/claude-mcp.py"
```

Verify the server and its paired tools in Claude Code with `/mcp`. A healthy native status only confirms the socket and token. Managed policy can still block [local MCP registration](https://code.claude.com/docs/en/mcp). Every desktop goal requires native review.

The launcher stores a reusable token at `~/.config/canopy/claude-mcp.token` with mode 600. Only the launcher and its MCP process need the token. Do not put it in Claude settings, prompts, or source control. To revoke, quit Canopy and relaunch without that digest, then run `claude mcp remove --scope local canopy` in the registered project.

## Run Claude Code as an external agent

**Settings → Models** keeps Claude Code disabled for typed and spoken tasks. Canopy has verified a restricted tool set with a fake provider, but the test sandbox cannot use your existing Claude Code sign-in. Canopy never uses that sign-in to run its own planner. The Anthropic API connection requires a separately supplied API key.

**Advanced → External tools** offers a separate, personal handoff in development builds. Claude Code can use its own tools, settings and permissions in that workspace. Sign in from Settings → Intelligence or directly in Claude Code, then refresh the sheet. When using a plan, [usage shares your Claude Code limits](https://support.claude.com/en/articles/15036540-use-the-claude-agent-sdk-with-your-claude-plan). Canopy cannot check or cap extra usage if enabled. Distribution or hosting requires an applicable [Anthropic commercial agreement](https://code.claude.com/docs/en/legal-and-compliance). Release builds disable the sheet’s integration unless compiled with `CANOPY_ENABLE_CLAUDE_CODE`. That flag never enables the Models route.

Install your own [Claude Code CLI](https://code.claude.com/docs/en/cli-reference) and [claude-agent-acp](https://github.com/agentclientprotocol/claude-agent-acp) (CLI 2.1.327 or later). Canopy launches the adapter with `CLAUDE_CODE_EXECUTABLE` set to the local CLI. To select specific executables, set `CANOPY_CLAUDE_EXECUTABLE` and `CANOPY_CLAUDE_ACP_COMMAND` to absolute paths in the app's environment.

When launched from a shell, the external-agent helper forwards selected cloud settings such as Foundry endpoints, the Vertex project ID and the AWS region and profile. It also forwards HTTP and HTTPS proxy settings, proxy exclusions and CA certificate paths. Proxy URLs with embedded credentials block the handoff. The helper does not forward API keys, session tokens or custom authorization headers. Use the provider’s native sign-in before starting a handoff.

For a local readiness check from the project root, run the following with the virtual environment active:

```sh
PYTHONPATH=brain/src python3 -m canopy_brain.cli external-agent status --skip-auth-check
PYTHONPATH=brain/src python3 -m canopy_brain.cli mcp --status
```

Disabled or unpaired checks return a nonzero exit status. Add `--enable-external-agent` to `external-agent status` and omit `--skip-auth-check` to query the CLI's sign-in status.

## Configure a planner chain

```sh
PYTHONPATH=brain/src python3 -m canopy_brain.cli serve --provider gemini:gemini-2.5-flash,openrouter:anthropic/claude-sonnet-4,ollama:qwen2.5
```
