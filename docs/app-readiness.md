# App-Owned Readiness & Combined Doctor

Canopy separates **Canopy.app's own readiness** from the **terminal/CLI runtime**, because macOS TCC permissions granted to Terminal, iTerm, VS Code, or another editor do **not** apply to `Canopy.app`.

## 1. App-owned `readiness.json`

`Canopy.app` writes an allowlist-only readiness snapshot to:

```text
~/Library/Application Support/Canopy/readiness.json
```

It refreshes the file automatically on launch and when `Canopy.app` becomes active (`applicationDidBecomeActive`), so returning from macOS System Settings updates the snapshot without prompting or restarting.

Privacy and safety guarantees:

- Written atomically with directory mode `0700` and file mode `0600`.
- Strict allowlist (`schema_version: 1`, `privacy: "allowlist_only"`).
- Never reads or stores credentials/Keychain items, goals, free-form errors, Accessibility content, paths, endpoints, app bundle IDs of targets, audio, or images.
- Performs no network probes and triggers no permission prompts.

Included fields:

- Metadata: `updated_at` (ISO-8601 UTC), `pid`, `bundle_identifier`, `app_version`, `source` (`"app"`).
- Session state: `integration`, `mode`, `task_state`, `connection`, `app_target` (`known` / `unknown` / `external`), `local_only`, `drive_consent`, `unresolved_effects`.
- Recipients (categorical only): `planner_recipient`, `planner_fallback_recipient`, `stt_recipient`.
- Capture state: `microphone_capture`, `window_capture`.
- Permissions: `accessibility`, `screen_recording`, `microphone`, `input_monitoring`, `camera`.
- Global shortcut state: `shortcut.preferred`, `shortcut.active`, `shortcut.status` (`active`, `fallback`, `unavailable`, `disabled`, `unknown`).
- Classified issue IDs: `issues` (including `shortcut_unavailable`).

## 2. Combined doctor (`scripts/canopy-doctor.py`)

Run the read-only combined doctor using your existing Python environment:

```bash
python3 scripts/canopy-doctor.py
python3 scripts/canopy-doctor.py --json
```

Flags:

- `--readiness-path <path>`: Override the location of `readiness.json`.
- `--stale-seconds <seconds>`: Mark snapshots older than this as `STALE` (default: `300`).
- `--host <host>` / `--port <port>`: Validate loopback bind target (default: `127.0.0.1:8765`).
- `--app-bundle <path>`: Run read-only bundle layout/signing checks on a specific `Canopy.app`.

How status is reported:

- `app_status`: `ready`, `warning`, `stale`, `missing`, `invalid`, or `blocked` (e.g. unresolved desktop effects).
- `terminal_status`: Result of the existing `canopy_brain.cli.collect_doctor_report` checks (Python version, venv, dependencies, loopback bind, signing/TCC caveats, API key **names only**).
- `actionable_fixes`: Plain-language remediation tagged with `[app]`, `[terminal]`, or `[shared]`, pointing to the exact macOS System Settings pane or Canopy Settings screen.
- Stale snapshots are always flagged as `STALE` so outdated app permissions or shortcut state are never mistaken for current state.
- Any unexpected or malformed fields inside `readiness.json` are discarded before formatting or JSON output.
