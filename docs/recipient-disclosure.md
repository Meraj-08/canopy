# Menu-Bar Recipient Disclosure

The macOS menu-bar popover displays a concise, read-only summary of who can receive data and the current sharing state, with a direct link to the existing **Diagnostics & data recipients** sheet (`CanopyDiagnosticsView`).

## Guarantees

- **Derived from existing diagnostics state:** `MenuBarRecipientDisclosure` reuses `CanopyDiagnosticsModel` and `CanopyDiagnosticSnapshot` directly, so the popover and the full Diagnostics sheet stay consistent.
- **No false live claims:**
  - Microphone **enabled** without active streaming is shown as `On · not streaming` (never live).
  - OpenAI live audio streaming explicitly notes pre-wake-word audio when active.
  - Window sharing **enabled** is shown as `On · frame state unknown` because the latest successful frame state is not exposed here.
  - Held window capture is shown as `Held · none shared`.
  - Inconsistent capture states are shown as `Unknown state`.
- **Unknown and external recipients stay explicit:**
  - External-agent sessions display `External agent · recipient unknown`.
  - Unknown or custom routes display `Recipient unverified` rather than assuming local or offline execution.
  - Router routes (`OpenRouter`) note that a downstream host receives the request.
  - If `MenuBarPopoverView` is initialized without a disclosure snapshot, it fails closed to `.unavailable` (`Recipients unknown`).
- **Privacy and zero extra monitoring:**
  - Passes a neutral `PermissionSnapshot` to `CanopyDiagnosticsModel.snapshot` so rendering the popover does not poll permissions, add monitors, read Keychain/secrets, or contact any provider.
  - Never includes URLs, endpoints, API keys, raw provider specs, bundle identifiers, or free-form status text.

## Tests

Run offline unit tests for the disclosure model and popover initializer:

```sh
swift test -j 1 --filter MenuBarRecipientDisclosureTests
```
