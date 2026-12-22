# Canopy Clean-Mac Packaging

This document describes how Canopy builds a self-contained macOS bundle without
requiring a repository checkout or developer Python on the target Mac, while
preserving the existing developer bundle workflow.

## 1. Bundle Modes

| Mode | Command | Runtime Location | Intended Use |
| --- | --- | --- | --- |
| **Dev bundle** (default) | `./scripts/bundle.sh` | Repo `.venv/bin/python3` + checkout `brain/` | Local development in the checkout |
| **Brain-staged bundle** | `./scripts/bundle.sh --stage-brain` | `Canopy.app/Contents/Resources/brain/` + external Python 3.11+ | Staging verification without a portable Python build |
| **Self-contained clean-Mac bundle** | `./scripts/bundle.sh --python-runtime <dir> [--site-packages <dir>]` | `Contents/Resources/python/bin/python3` + `Contents/Resources/brain/` | Clean macOS 14+ without checkout or developer Python |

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
   `websockets>=12.0`).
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

# Dry-run validate source layout & planned bundle IDs without building/signing
./scripts/bundle.sh --dry-run --json

# Verify an existing bundle directory, manifest checksums, hygiene, and notary gates
./scripts/bundle.sh --verify-only --bundle-dir <path> --verify-manifest --check-notary --json

# Verify staged Resources directly
./scripts/bundle-stage-runtime.sh --dest <path>/Canopy.app/Contents/Resources --verify-manifest --json
```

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

The build does not create a certificate or change trust settings. It does not
grant Accessibility, Screen Recording, Microphone, or Camera, and it does not
promise that those permissions survive a rebuild. A stable local identity can
only make that possible when the operator signs with it; this repository does
not perform that grant.

`CANOPY_LOCAL_DEV_IDENTITY_ENUMERATOR` and `CANOPY_LOCAL_DEV_BUNDLE_SCRIPT` replace
the listing program and the bundle script. An empty, indirect, or non-executable
override aborts the build. They are how tests inject fakes. Unset, the build
uses the read-only listing command and `scripts/bundle.sh`.

### Automatic local identity (`make local-signing`, `make local-app`)

An ad-hoc signature changes with every build, so macOS drops Canopy's permissions each
time. This opt-in keeps one self-signed certificate, `Canopy Local Dev`, for local builds:

```bash
make local-signing   # once: creates it, or confirms the existing one
make local-app       # builds with it. Never creates one. Fails instead of going ad-hoc
```

| What | Where |
| --- | --- |
| Certificate and key | `~/Library/Keychains/canopy-signing.keychain-db`, never the login keychain |
| Keychain password | `~/Library/Application Support/Canopy/signing-keychain.password` (mode 600) |
| Certificate SHA-1 | `~/Library/Application Support/Canopy/signing-identity.sha1` (mode 600) |

- The certificate can only sign code, lasts 10 years, and is never trusted. No `sudo`.
- `codesign` can use the key without asking. If macOS ever shows a password or trust prompt,
  do not approve it. The script stops after 30 seconds.
- Any program running as your user can read the password file, so it could sign as this
  identity too. Do not use it for anything but local builds.
- Signing names the keychain directly. The keychain search list does not change, and is put
  back if macOS changes it.
- An incomplete or changed identity is refused, never replaced: a new certificate means
  granting every permission again.
- `--check-notary` and `scripts/dmg.sh` refuse apps signed with it in every mode.
- The signature requirement names the app identifier and this certificate, so it is the same
  for every build. macOS decides whether a permission is kept.

To remove it, then allow Canopy's permissions again after the next build:

```bash
security delete-keychain ~/Library/Keychains/canopy-signing.keychain-db
rm ~/Library/Application\ Support/Canopy/signing-keychain.password \
   ~/Library/Application\ Support/Canopy/signing-identity.sha1
```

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
The packager never installs, opens Finder, modifies Keychain/trust settings, signs, or
hits the network.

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
  symlink pointing strictly to `/Applications`, and a matching `.sha256`
  sidecar.

Verification mounts the DMG strictly read-only inside a private `mktemp -d`
mountpoint (`-nobrowse -readonly`) and detaches it on exit.

## 7. Clean-Mac Human Gates (Not Verifiable Offline)

The following gates **cannot** be completed by offline scripts or CI without a
Developer ID certificate and a clean macOS 14+ machine/VM:

1. **Developer ID Application signing** with hardened runtime and secure
   timestamp on every nested Mach-O binary in `Contents/Resources/python/`.
2. **Apple notarization & stapling**:
   `xcrun notarytool submit` followed by `xcrun stapler staple` and
   `xcrun stapler validate`.
3. **Gatekeeper assessment** on a clean macOS 14+ Mac (`spctl --assess --type execute --verbose`)
   with no Xcode, Homebrew, repo checkout, or developer Python installed.
4. **Fresh first-launch & offline preview**: launch from `/Applications/Canopy.app`,
   confirm bundled Python 3.11+ starts `canopy_brain` on loopback with
   `PYTHONNOUSERSITE=1` and `PYTHONDONTWRITEBYTECODE=1`, and run local demo/dry-run.
5. **TCC permissions & upgrade persistence**: grant Accessibility, Screen Recording,
   Microphone, and Camera for the installed bundle identity, then perform a manual
   upgrade and confirm grants persist.
6. **Optional local Whisper STT (V04 helper-only or legacy pair)**:
   - **No-voice** (default): neither `whisper-cli` nor `ggml-base.bin` is bundled.
   - **Helper-only (V04)**: pass `--whisper-helper-dir <dir>` (or `CANOPY_WHISPER_HELPER_DIR` /
     `CANOPY_WHISPER_HELPER_ONLY=1`) to bundle a signed `Contents/MacOS/whisper-cli`,
     `Contents/Resources/whisper-license.txt`, and `Contents/Resources/whisper-helper-manifest.json`
     without `ggml-base.bin`. Optional `CANOPY_WHISPER_SHA256`, `CANOPY_WHISPER_VERSION`, and
     `CANOPY_WHISPER_COMMIT` pin and record helper build provenance. `scripts/bundle.sh --verify-only`
     checks `otool -L` dependencies (failing on non-system `/opt/homebrew`, `/usr/local`, or `/Users`
     absolute library paths unless `--allow-dev-paths` is passed) and validates manifest SHA-256 and mode.
   - **Legacy helper + model pair**: set `CANOPY_WHISPER_DIR` without `--whisper-helper-only` to
     verify `ggml-base.bin` SHA-1 (`465707469ff3a37a2b9b8d8f89f2f99de7299dac`), bundle both files,
     sign `whisper-cli`, and write `whisper-helper-manifest.json` with `mode: "legacy-pair"`.
   - If `scripts/fixtures/whisper-self-test.wav` exists when staging, `scripts/bundle.sh` copies it
     to `Contents/Resources/whisper-self-test.wav` and records `fixture_file` in
     `whisper-helper-manifest.json`.
   - At launch, `BrainProcessManager.whisperHelper(in:)` returns `Contents/MacOS/whisper-cli`,
     `BrainProcessManager.whisperSelfTestFixture(in:)` returns
     `Contents/Resources/whisper-self-test.wav`, and `BrainProcessManager.discoverBundledSpeech(in:)`
     reports `.none`, `.helperOnly`, or `.legacyPair`. All lookups are dynamic (no stale cache).
     `BrainProcessManager.configureBundledSpeech(in:bundle:verifiedExternalModelPath:)` pairs a
     helper-only bundle with a verified external regular-file model path without overriding
     explicit `CANOPY_STT`, `CANOPY_WHISPER_BIN`, or `CANOPY_WHISPER_MODEL` variables.
   - **Clean-Mac human gate**: verify the real signed `whisper-cli` executes on target architecture
     (`arm64` / `x86_64`) without Homebrew or Xcode installed.
