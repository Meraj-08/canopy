# Canopy release notes

## Unreleased (no release published yet)

### Release pipeline & installer
- Added a draft-only GitHub Actions release workflow (`.github/workflows/release.yml`) triggered only by a `v*.*.*` tag or manual `workflow_dispatch`. Actions are pinned by full commit SHA with minimum permissions.
- Builds and verifies the macOS DMG via existing `scripts/bundle.sh` and `scripts/dmg.sh`, generates `SHA256SUMS`, an SPDX JSON SBOM (`anchore/sbom-action`), and a GitHub build provenance attestation (`actions/attest-build-provenance`), and creates a **draft** release only.
- Developer ID signing and Apple notarization stay optional steps gated strictly on secrets; without them, the workflow builds an honestly labeled `-adhoc.dmg` with macOS first-open steps.
- Added `install.sh` (one-line installer) and offline test suite `scripts/install-test.sh`: downloads only from `github.com/Meraj-08/canopy/releases`, verifies `SHA256SUMS` before installing, needs no `sudo`, refuses to replace a running app silently, keeps settings/history/Keychain, and fails clearly when no release exists.

### Merged on `main` since the previous draft
- **Safety & desktop control:**
  - General Drive actions gated on local consent and one-use native approval (#132).
  - Reidentify controls after layout changes and refuse stale pictures (#134).
  - Stop Pip on steady pointer movement and keep approval cards usable (#101).
  - After-read gating and stricter action checks (#140).
  - Displays and creative workflow support (#136).
- **Models, privacy & app notes:**
  - DeepSeek and address-bound compatible model services (#139).
  - Saved sharing choices for each company (#135).
  - Opt-in app notes in normal tasks (#137).
  - Browser handoff before no-model selection (#145).
- **Command panel, History & Watch:**
  - Connected the command panel and menu bar (#144).
  - Opened the History window from the app (#103).
  - Watch and Guide refinements (#141).
- **Paired agent tools (MCP):**
  - Read-only MCP observation for paired agents (#131).
  - Native gating and audit for paired agent observations in the Mac app (#142).
- **Voice qualification:**
  - Qualification kit, continuous gap feedback, and trilingual stop/corrections (#138).
- **Packaging & CI:**
  - Isolated offline clean-install and upgrade verification (`scripts/bundle-install-upgrade-test.sh`), unconditional fixture/sample rejection, and `--check-no-mocks` release gate (#133).
  - Scoped CI checks on pull requests and `main` (#146, #147).

### Pending on open pull requests
- Opt-in live view for OpenAI API models: a warm hosted view of the shared window while Pip acts, and typed questions answered during an action. Tested against a scripted server only.

### Unverified release checks
- First published GitHub release, clean-Mac installation from a Developer ID signed and notarized DMG, and Gatekeeper checks.
- macOS TCC permission persistence across an app upgrade on a clean Mac account.
- First verified end-to-end task (`Open TextEdit, create a new blank document, and type Canopy test`) in the reworked app.
- Live voice recognition across real speakers (English, Hindi, Hinglish), multi-display window placement, Photoshop/creative export, Watch long-run reliability, live YouTube compatibility, and matched competitor comparisons.

See [Mac packaging](../packaging.md) and [Setup](../setup.md) for current instructions and limits.