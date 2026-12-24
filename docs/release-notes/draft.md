# Canopy release notes

## Unreleased

### Packaging, install checks, and release gates
- Added an isolated offline clean-install and upgrade verification script (`scripts/bundle-install-upgrade-test.sh`) covering DMG installation into a temporary Applications folder, settings and history preservation across builds, onboarding non-recurrence after completion, and `canopy-doctor.py` environment checks.
- Extended bundle verification (`scripts/bundle.sh`, `scripts/bundle-stage-runtime.sh`, `scripts/dmg.sh`) to reject test fixtures, sample data, and developer smoke binaries unconditionally, enforce `--check-no-mocks` for release DMGs, and report missing bundled parts, processor architecture mismatches (`arm64` vs `x86_64`), low disk space, and offline mode clearly.
- Prepared Developer ID signing (`CANOPY_SIGN_IDENTITY`) and Apple notarization steps in [Mac packaging](../packaging.md); both stay off by default and no certificates or Keychain entries are created or used by Canopy scripts.

### App & runtime changes on `main` (offline checks only unless noted)
- Pip opens a command panel with progress, review, and stop controls. Canopy replies in writing and supports reviewed voice input (`Whisper` and `Apple Speech`, tagged Early pending live speaker checks).
- Conversation history stays on this Mac (`~/Library/Application Support/Canopy/Conversations/history.json`). Private mode keeps the session in memory without writing to disk.
- Combined offline diagnostics (`scripts/canopy-doctor.py`) separate app-owned `readiness.json` from terminal checks without making network calls or reading secrets.
- Browser lookup previews an exact-title YouTube result in an embedded WebKit view; live YouTube compatibility remains unverified.

### Unverified release checks
- Clean-Mac installation from a Developer ID signed and notarized DMG.
- macOS TCC permission persistence across an app upgrade on a clean Mac account.
- First verified end-to-end task (`Open TextEdit, create a new blank document, and type Canopy test`) in the reworked app.
- Live voice recognition across real speakers (English, Hindi, Hinglish), multi-display window placement, Photoshop/creative export, Watch long-run reliability, and matched competitor comparisons.

See [Mac packaging](../packaging.md) and [Setup](../setup.md) for current instructions and limits.
