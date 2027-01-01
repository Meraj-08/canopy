# Canopy Clean-Mac Packaging

This document describes how Canopy builds a self-contained macOS bundle without
requiring a repository checkout or developer Python on the target Mac, while
preserving the existing developer bundle workflow.

## 1. Bundle Modes

| Mode | Command | Runtime Location | Intended Use |
| --- | --- | --- | --- |
| **Dev bundle** (default) | `./scripts/bundle.sh` | Repo `.venv/bin/python3` + checkout `brain/` | Local development in the checkout |
| **Brain-staged bundle** | `./scripts/bundle.sh --stage-brain` | `Canopy.app/Contents/Resources/brain/` + external Python 3.11+ | Staging verification without a portable Python build |
- **Self-contained clean-Mac bundle**: `./scripts/bundle.sh --python-runtime <dir> [--site-packages <dir>]` — stages `Contents/Resources/python/bin/python3` + `Contents/Resources/brain/` for clean macOS 14+ without checkout or developer Python.
- **Mock-free release verification**: pass `--check-no-mocks` to `scripts/bundle.sh` (automatically enabled by `scripts/dmg.sh --mode release`) to reject `fake:demo` defaults and user-visible mock/simulation/dry-run strings. Test fixtures, sample data files, `tests/`, and `CanopySmoke` / `CanopyLiveSmoke` binaries are rejected unconditionally during verification and runtime staging.

The app ships [ThirdPartyNotices.txt](../Resources/ThirdPartyNotices.txt) in
`Contents/Resources/`. About shows the Freefall onboarding credit and complete MIT
license under Licences. Developer verification warns if the file is missing or
empty. Release verification and doctor checks block on that condition.

Nothing in `scripts/bundle.sh` or `scripts/bundle-stage-runtime.sh` downloads
packages from the internet, installs tools globally, or modifies system Python.

## 2. Runtime Staging Contract (`scripts/bundle-stage-runtime.sh`)

When staging into `Canopy.app/Contents/Resources/`:

1. **Brain package**: Copies `brain/pyproject.toml` and `brain/src/canopy_brain`
   into `Contents/Resources/brain/`, stripping `__pycache__`, `*.pyc`, `*.pyo`,
   `.pytest_cache`, `tests/`, and `.DS_Store`.
2. **Portable Python 3.11+ runtime** (optional via `--python-runtime` /
   `CANOPY_PYTHON_RUNTIME_DIR`): Verifies `bin/python3` is executable and >= 3.11,
   copies it into `Contents/Resources/python/`, and optionally overlays a
   pre-populated offline `--site-packages` directory (must provide the runtime
   dependencies declared in `brain/pyproject.toml`: `httpx>=0.27.0`,
   `websockets>=15.0`).
3. **Hygiene audit** (fails closed unless `--allow-dev-paths` is explicitly set
   for local diagnostics):
   - Rejects forbidden files (`.env`, `.env.*`, `*.pem`, `*.key`, `*.p12`,
     `*.pfx`, `*.mobileprovision`, `id_rsa`, `id_ed25519`, `credentials.json`,
     `secrets.json`).
   - Scans text configs/sources for common key patterns (`sk-`, `AIza`, `ghp_`,
     `AKIA`, `BEGIN ... PRIVATE KEY`).
   - Rejects machine-specific absolute paths (`/Users/...`, `/home/...`,
     `/private/var/folders/...`) in configs, metadata, and `bin/*` scripts.
   - Rejects symlinks that escape the staged runtime root.
4. **Deterministic manifest & checksums**:
   - `Contents/Resources/runtime-manifest.json` (`schema_version: 1`, sorted
     JSON keys, no machine-specific paths).
   - `Contents/Resources/SHA256SUMS` (sorted relative-path SHA-256 digests
     covering `brain/`, `python/` if staged, and `runtime-manifest.json`).

## 3. Runtime Discovery & Isolation

`BrainProcessManager.resolveRuntimePython(in:)` resolves Python in this order:

1. Explicit `pythonExecutable` override passed by the caller.
2. Bundled relocatable runtime: `<root>/python/bin/python3`.
3. Developer checkout venv: `<root>/.venv/bin/python3`.
4. Otherwise `/usr/bin/env`, which `BrainProcessManager.validateLaunchPlanReadiness`
   **blocks** so Canopy never silently runs macOS system Python 3.9.

When `BrainProcessManager.start(...)` launches from a sealed bundle
(`isSealedBundleRuntime(executablePath:)` or `brain/src` inside
`/Contents/Resources/`), it sets:

- `PYTHONNOUSERSITE=1` (prevents leaking user site-packages from the target Mac)
- `PYTHONDONTWRITEBYTECODE=1` (prevents writing `.pyc` files inside the signed `.app` bundle)

`LiveSessionController.locateRepoRoot()` checks `Bundle.main.resourceURL` first,
then falls back to parent directories and `cwd` for dev checkouts.

## 4. Verification, Signing, and Notarization Gates

### Offline verification

```bash
# Run isolated offline packaging tests in a private temp directory
./scripts/bundle-test.sh

# Run isolated clean-install, upgrade, and doctor environment checks in a private temp directory
./scripts/bundle-install-upgrade-test.sh

# Dry-run validate source layout & planned bundle IDs without building/signing
./scripts/bundle.sh --dry-run --json

# Verify an existing bundle directory, manifest checksums, hygiene, mock-free gate, and notary gates
./scripts/bundle.sh --verify-only --bundle-dir <path> --verify-manifest --check-no-mocks --check-notary --json

# Verify staged Resources directly
./scripts/bundle-stage-runtime.sh --dest <path>/Canopy.app/Contents/Resources --verify-manifest --json
```

### Environment Failure Checks

`scripts/bundle.sh`, `scripts/bundle-stage-runtime.sh`, `scripts/dmg.sh`, and `scripts/canopy-doctor.py` fail closed with plain-language messages (without touching Keychain or the network) when:

- **Missing bundled parts**: `Info.plist`, `Canopy`, `Canopy.icns`, `hindi.gbnf`, `ThirdPartyNotices.txt`, `brain/`, `python/bin/python3`, `runtime-manifest.json`, `SHA256SUMS`, or incomplete `whisper-cli` helper artifacts are absent.
- **Wrong processor type**: bundled Mach-O binaries (`Canopy`, `whisper-cli`, `python3`) or `runtime-manifest.json` do not match the Mac's processor architecture (`arm64` vs `x86_64`).
- **Low disk space**: free space on the target volume is below the required threshold before staging, building, packaging a DMG, or running `canopy-doctor.py` (warning below 8 GB; blocked below 1 GB in doctor/build).
- **No internet**: all packaging and doctor checks run completely offline (`network_calls_made: false`); `canopy-doctor.py` states clearly that direct Mac commands and local models work without internet while online models, manual update checks, and Whisper downloads stop with an offline message.

### Inside-out signing order

1. Nested Mach-O binaries inside `Contents/Resources/python/` (`.so`, `.dylib`,
   `bin/*`) and optional `Contents/MacOS/whisper-cli`.
2. Outer `Canopy.app` and `FieldNotes.app` bundles.

With `CANOPY_SIGN_IDENTITY="Developer ID Application: <Team>"`, `bundle.sh`
passes `--options runtime --timestamp`. Ad-hoc signing (`-`) is allowed only for
local development builds and triggers warnings because rebuilds change CDHash
and break TCC permission persistence across upgrades.

### Opt-in local development identity

`make local-dev-sign` and `make local-dev-app` are not part of `make app` or
`make test`. `make app` and Developer ID notarization stay on
`CANOPY_SIGN_IDENTITY` and `scripts/bundle.sh`. Set the values in the
environment before invoking Make. The recipes do not embed those values in
shell text.

- `CANOPY_LOCAL_DEV_IDENTITY`: the full identity string the operator chooses.
- `CANOPY_LOCAL_DEV_IDENTITIES_FILE`: optional for the build, required for the
  plan. A regular text file with one identity per line. Blank lines and `#`
  comments are ignored.

`make local-dev-sign` only prints a plan. It does not list Keychain identities,
sign, create a certificate, or change trust settings. The identity must appear
once in the catalog and must not be a proper prefix of another line.

`make local-dev-app` is the explicit local app build. It lists existing
code-signing identities with the fixed read-only command
`security find-identity -p codesigning -v`, accepts the chosen name only when
that listing contains it once and not as a prefix of another name, and then
runs `scripts/bundle.sh` with `CANOPY_SIGN_IDENTITY` set to that name. If a
catalog file is also set, the same unique match is required there. Ad-hoc names
(`-`, `adhoc`, `ad-hoc`, `ad hoc`) and `Developer ID Application:` or
`Developer ID Installer:` names are rejected. A failed check does not run
`bundle.sh`, so this target cannot fall back to ad-hoc signing.

To pin an existing local certificate, set `CANOPY_LOCAL_DEV_IDENTITY` as above
and run the following command with an absolute path and the certificate's
40-digit hexadecimal fingerprint.

```sh
python3 scripts/local-dev-identity.py --build --keychain "$KEYCHAIN_PATH" --fingerprint "$FINGERPRINT"
```

This option scopes the valid identity listing and each signing call to that
file. Exactly one valid code-signing identity must be listed, and both its
name and fingerprint must match. This tooling does not create or unlock
a keychain. Use the normal Developer ID workflow for distribution.

The build does not create a certificate or change trust settings. It does not
grant Accessibility, Screen Recording, Microphone, or Camera, and it does not
promise that those permissions survive a rebuild. A stable local identity can
only make that possible when the operator signs with it; this repository does
not perform that grant.

`CANOPY_LOCAL_DEV_IDENTITY_ENUMERATOR` and `CANOPY_LOCAL_DEV_BUNDLE_SCRIPT` replace
the listing program and the bundle script. An empty, indirect, or non-executable
override aborts the build. They are how tests inject fakes. Unset, the build
uses the read-only listing command and `scripts/bundle.sh`.

## 5. Manual Upgrade & Rollback Procedure

Automatic updating is **not** shipped yet. Perform upgrades manually:

1. **Quit Canopy** completely and verify no `canopy_brain` process is running.
2. **Back up the current app**:
   ```bash
   ditto /Applications/Canopy.app ~/Backups/Canopy-<old-version>.app
   ```
3. **Verify the new bundle before installing**:
   ```bash
   ./scripts/bundle.sh --verify-only --bundle-dir <new-dir> --verify-manifest --check-notary
   ```
   Confirm `0 fail` and confirm `TeamIdentifier` / `CFBundleIdentifier` match the
   previous install so macOS TCC permissions persist.
4. **Replace atomically** (move old aside, move new into `/Applications/`).
5. **Launch and check** local readiness without granting new permissions until
   prompted.
6. **Rollback if needed**: Quit Canopy, move the new app out of `/Applications/`,
   and restore `~/Backups/Canopy-<old-version>.app` to `/Applications/Canopy.app`.
   User settings, conversations, and Keychain entries remain in user storage
   (`~/Library/Application Support/Canopy` and login Keychain) and are not
   removed when swapping the `.app` bundle.

## 6. Self-Contained Installer Disk Image (`scripts/dmg.sh`)

Canopy provides a repeatable local command to package and verify a compressed
read-only `UDZO` `.dmg` containing `Canopy.app` (and `FieldNotes.app` when
present), an `/Applications` shortcut symlink, and a `.sha256` sidecar. It
checks each included app against the requested signing mode using
`scripts/bundle.sh --verify-only --optional-fieldnotes --verify-manifest --require-python --check-notary --json`.
Build and dry-run inputs must be trusted because they probe the bundled Python version.
Mounted images use `--metadata-only` to avoid executing payload binaries.
The packager never installs, modifies Keychain or trust settings, signs, or
accesses the network.

For the Sky layout, use `--sky --mode ad-hoc` with a staging directory containing
only `Canopy.app` and the default system Applications shortcut. Sky builds use
Swift and automate Finder to save the layout on a private writable image.
macOS may ask for permission to control Finder. Dry runs and verification
do not automate Finder. Sky builds and `--sky --verify-only` require Python 3
with `ds_store==1.3.4` and `mac_alias==2.2.4`. Pass `--sky` during verification
to check the saved view, icon positions and background alias against the mounted
volume and file. The Sky layout hides the bundled `INSTALL-ADHOC.txt` notes.

```bash
# Run offline DMG regression tests (private mktemp -d + real hdiutil round-trip)
make test-dmg

# Dry-run validate a staged release bundle without creating a DMG
./scripts/dmg.sh --bundle-dir <dir> --output dist/Canopy-<version>-release.dmg --mode release --dry-run --json

# Package and verify a Developer ID signed & notarized release DMG (default mode)
make dmg BUNDLE_DIR=<dir> DMG_OUT=dist/Canopy-<version>-release.dmg

# Package and verify a local ad-hoc DMG (requires explicit opt-in and honest filename)
./scripts/dmg.sh --bundle-dir <dir> --output dist/Canopy-<version>-adhoc.dmg --mode ad-hoc --json

# Non-destructively verify an existing DMG and its .sha256 sidecar
make dmg-verify DMG_OUT=dist/Canopy-<version>-release.dmg DMG_MODE=release
```

### Release vs. Ad-Hoc Labeling Rules

- **`--mode release` (default):** Requires `signing_class == "developer-id"`,
  hardened runtime, secure timestamp, and (unless `--pre-notary` is passed)
  stapled notarization ticket and Gatekeeper pass. Rejects `--allow-dev-paths`,
  ad-hoc/unsigned bundles, and filenames containing `adhoc`/`unsigned`.
- **`--mode ad-hoc` (explicit opt-in):** Refuses deceptive filenames
  (`release`, `signed`, `notarized`, `official`, `production`) and requires
  `adhoc`, `ad-hoc`, or `local` in the filename. Stages `INSTALL-ADHOC.txt`
  inside the disk image noting that it is not Developer ID signed or notarized
  and that rebuilds may reset TCC permissions.
- **Both modes:** Require bundled `Contents/Resources/python/bin/python3`,
  valid `runtime-manifest.json` + `SHA256SUMS`, complete whisper artifacts
  (`whisper-helper-manifest.json`, `whisper-license.txt`,
  `whisper-self-test.wav`) when `whisper-cli` is present, an `/Applications`
  symlink pointing strictly to `/Applications` (unless using `--user-applications`), and a matching `.sha256`
  sidecar.

Pass `--require-whisper` when building or verifying a voice test image to
require the executable and its supporting files. To make a Canopy-only image,
give `--bundle-dir` a staging directory containing only `Canopy.app`.
For an existing per-user install, use `--user-applications` in ad-hoc mode
when building and verifying. This layout omits the system Applications
shortcut and guides the user to `~/Applications` without embedding a home path.

Verification mounts the DMG strictly read-only inside a private `mktemp -d`
mountpoint (`-nobrowse -readonly`) and detaches it on exit.

### Optional Local Whisper STT (`whisper-cli`)

- **No-voice** (default): neither `whisper-cli` nor `ggml-base.bin` is bundled.
- **Helper-only (V04)**: pass `--whisper-helper-dir <dir>` (or `CANOPY_WHISPER_HELPER_DIR` / `CANOPY_WHISPER_HELPER_ONLY=1`) to bundle a signed `Contents/MacOS/whisper-cli`, `Contents/Resources/whisper-license.txt`, and `Contents/Resources/whisper-helper-manifest.json` without `ggml-base.bin`. Optional `CANOPY_WHISPER_SHA256`, `CANOPY_WHISPER_VERSION`, and `CANOPY_WHISPER_COMMIT` pin and record helper provenance. `scripts/bundle.sh --verify-only` checks `otool -L` dependencies (failing on non-system `/opt/homebrew`, `/usr/local`, or `/Users` paths unless `--allow-dev-paths` is passed) and validates manifest SHA-256 and mode.
- **Legacy helper + model pair**: set `CANOPY_WHISPER_DIR` without `--whisper-helper-only` to verify `ggml-base.bin` SHA-1 (`465707469ff3a37a2b9b8d8f89f2f99de7299dac`), bundle both files, sign `whisper-cli`, and write `whisper-helper-manifest.json` with `mode: "legacy-pair"`.
- When `whisper-cli` is bundled and `scripts/fixtures/whisper-self-test.wav` exists, `scripts/bundle.sh` stages it to `Contents/Resources/whisper-self-test.wav`.

## 7. Prepared Developer ID Signing & Notarization (Off by Default)

Developer ID signing and Apple notarization stay **off by default**. Repository scripts never create, request, or use any Apple certificate or account, and never touch the macOS Keychain or trust settings. When an operator supplies their own certificate and notarization profile for a public release:

1. **Build and sign inside-out** with your own `Developer ID Application` identity (adds `--options runtime --timestamp` on nested Mach-O libraries/binaries, `whisper-cli`, and outer bundles `Canopy.app` and `FieldNotes.app`):
   ```bash
   CANOPY_SIGN_IDENTITY="Developer ID Application: <Team Name> (<TEAMID>)" \
     ./scripts/bundle.sh --python-runtime <dir> --site-packages <dir> --check-no-mocks
   ```
2. **Stage the release directory** (`scripts/dmg.sh` packages every `.app` in `--bundle-dir` and requires a passing stapler check on each one in `--mode release`):
   - For a Canopy-only release DMG (recommended for end users), copy `dist/Canopy.app` alone into a clean release directory (for example `dist-release/Canopy.app`).
   - If keeping `FieldNotes.app` alongside `Canopy.app`, run the notarization, stapling, and assessment steps on **both** `Canopy.app` and `FieldNotes.app`.
3. **Package a pre-notary release DMG** (verifies Developer ID, hardened runtime, timestamp, bundled Python, manifest, and no mocks):
   ```bash
   ./scripts/dmg.sh --bundle-dir dist-release --output dist/Canopy-<version>-pre-notary.dmg --mode release --pre-notary --json
   ```
4. **Submit for notarization, staple, and validate every included app** (operator-managed Apple account & keychain profile only; Canopy never creates or reads them):
   ```bash
   # Notarize an archive of every included app (or submit each app zip / pre-notary DMG)
   xcrun notarytool submit dist/Canopy-<version>-pre-notary.dmg --keychain-profile "<profile>" --wait
   # Staple and assess each .app included in --bundle-dir (repeat for FieldNotes.app if included)
   xcrun stapler staple dist-release/Canopy.app
   xcrun stapler validate dist-release/Canopy.app
   spctl --assess --type execute --verbose dist-release/Canopy.app
   ```
5. **Build and verify the final notarized release DMG** (notarize and staple the final `.dmg` as well if distributing outside a browser quarantine flow, then verify):
   ```bash
   ./scripts/dmg.sh --bundle-dir dist-release --output dist/Canopy-<version>-release.dmg --mode release --json
   ```

## 8. Clean-Mac Account Human Checklist (Unverified Until Live Session)

Run `./scripts/bundle-install-upgrade-test.sh` first to verify clean install, settings/history preservation across upgrade, and doctor checks in an isolated temporary folder (`--with-swift-tests` also runs the Swift onboarding and history persistence unit tests). The following steps require a clean macOS 14+ user account (no Xcode, Homebrew, or checkout) with the user:

1. **Clean install**: Mount the verified DMG, drag `Canopy.app` to `/Applications`, launch it once, and confirm Gatekeeper opens it without Xcode or developer Python.
2. **Onboarding & permissions**: Confirm onboarding opens at Step 1, grant Accessibility (and Screen Recording only if testing window sharing) in System Settings, and verify `readiness.json` reflects the grants without needing Terminal permissions.
3. **First verified task**: From onboarding Step 4 (or the command panel), run `Open TextEdit, create a new blank document, and type Canopy test` (or a direct command without a model). Confirm the result is read back and recorded in History.
4. **Upgrade persistence**: Quit Canopy, install a newer build signed with the same `CFBundleIdentifier` and Team ID over `/Applications/Canopy.app`, and launch again. Confirm saved settings and History remain intact, macOS permissions do not re-prompt, and onboarding does **not** open again.
5. **Optional local Whisper helper**: If `whisper-cli` is bundled, verify it runs on the target architecture (`arm64` / `x86_64`) without Homebrew or Xcode installed.

All five clean-Mac human gates above remain **unverified** until executed on a clean macOS 14+ account.

## 9. GitHub Actions Draft Release Workflow & One-Line Installer

`.github/workflows/release.yml` builds a **draft** GitHub release when triggered by a version tag (`v*.*.*`) or manually via `workflow_dispatch`. It never publishes automatically, never creates tags, and pins every third-party action by full commit SHA with minimum permissions (`contents: read` at the workflow level; `contents: write`, `id-token: write`, and `attestations: write` scoped strictly to the release job).

### What the workflow produces

- Runs `./scripts/bundle-test.sh` and `./scripts/dmg-test.sh` first.
- Stages a pinned, relocatable `python-build-standalone` 3.12 `arm64` runtime (verified by SHA-256), installs hash-pinned runtime dependencies from `scripts/release_brain_requirements.txt` (`--no-deps --require-hashes --only-binary :all:`), strips test suites/caches/non-certifi `.pem` files, and checks `otool -L` to ensure no non-relocatable library paths remain.
- Passes the release version (`CANOPY_APP_VERSION`) and build number (`CANOPY_BUILD_NUMBER`) to `scripts/bundle.sh` and verifies `Info.plist` matches before packaging.
- Builds and verifies `Canopy.app` via `scripts/bundle.sh --check-no-mocks --verify-manifest --require-python`. For Developer ID builds, `scripts/bundle.sh` signs `Canopy.app` with `--options runtime --timestamp --entitlements Resources/Canopy.entitlements` (minimal `com.apple.security.device.audio-input` only; `CanopyCamera` is not linked into the shipped `Canopy` target) and verifies the entitlement is present. Ad-hoc builds remain unchanged.
- Currently builds **Apple silicon (`arm64`)** DMGs only (`macos-15` runner); Intel (`x86_64`) Macs should build from source.
- Packages and verifies the DMG via `scripts/dmg.sh`:
  - `Canopy-<version>-<arch>.dmg` when Developer ID signing secrets are set (`--mode release`).
  - `Canopy-<version>-<arch>-adhoc.dmg` when signing secrets are absent (`--mode ad-hoc`), with honest first-open instructions in the draft release notes.
- Generates an SPDX JSON SBOM (`Canopy-<version>-<arch>.spdx.json`) via `anchore/sbom-action`.
- Generates and checks `SHA256SUMS` covering the DMG and SBOM.
- Attests build provenance for the DMG, SBOM, and `SHA256SUMS` via `actions/attest-build-provenance`.
- Marks versions with a hyphenated suffix (for example `v0.2.0-rc.1`) as **prereleases**, so publishing one does not make it the `latest` release that `install.sh` installs by default. `+build` metadata alone does not count.
- Creates a **draft** release (`draft: true`) pinned to `target_commitish: ${{ github.sha }}` (and fails early on manual runs if the tag already exists on a different commit).

### Optional signing and notarization secrets

Without these secrets, the workflow builds an honestly labeled ad-hoc DMG and skips notarization:

- Signing: `APPLE_DEVELOPER_ID_APPLICATION`, `APPLE_DEVELOPER_ID_CERT_P12` (base64 `.p12`), `APPLE_DEVELOPER_ID_CERT_PASSWORD`.
- Notarization (requires signing secrets too): `APPLE_ID`, `APPLE_TEAM_ID`, `APPLE_APP_PASSWORD`.

The temporary signing keychain and notarization profile are deleted in an `always()` cleanup step.

### Installer and update recovery

The notarized release path signs the final DMG as `dev.canopy.Canopy.dmg` before notarizing, stapling and computing the published checksum. Release owners must publish the public team ID independently for [first installs](setup.md#install-once-a-release-is-published). Keep the Developer ID team, bundle ID and designated requirement stable. Increase both the semantic version and numeric workflow build number. Development and pre-notary images do not qualify.

`bundle.sh` places `install.sh` in Resources and records its SHA-256 in the signed Info.plist. Opted-in installations pass the authenticated script and exact tag to a clean shell after normal quit. The installer rechecks GitHub metadata, the checksum and the Developer ID of the disk image before mounting read-only. It checks the staged app signature, identity, version, build and Gatekeeper assessment and checks again for running processes before the atomic swap. A filesystem without atomic exchange support fails closed.

If verification after replacement fails, the installer swaps the prior bundle back. A failed rollback or uncatchable interruption can leave a hidden `.canopy-stage.*` folder beside the app. Preserve it and verify both copies before restoring the prior verified app to the original path while Canopy is closed. A leftover empty `.canopy-install.lock` directory can be removed once no installer is running. Rollback covers the install transaction only. A later launch failure or permission prompt needs independent investigation.

Run its offline integration tests against a local loopback fake release server:

```bash
./scripts/install-test.sh
```
