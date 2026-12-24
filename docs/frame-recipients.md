# Windows and Linux screen recipients

The Windows and Linux clients can open an authenticated connection to a local brain for a text request, a written reply, status and Stop. They do not discover a live recipient list or stream frames. Readiness, self-test and that text connection do not grant consent or send frames. The list below shows **saved permissions**, not active destinations.

Set `CANOPY_OWNER_TOKEN` and pass `--brain ws://127.0.0.1:8765/ws`. The token stays on this computer and is not written into the socket. Without that token the client stays a preview and sends nothing. `--text` sends one request after the brain proves it knows the token. `--stop` ends the task before a late reply can change anything. While that request is still waiting, press Enter or Ctrl-C in the same session. That sends Stop on the open connection, then closes it. Typing `stop` and Enter does the same. A wait longer than 45 seconds is a failure, and the client disconnects. A password, code or card number is refused on this computer. An action is offered only when this client can check the target and the result. That check is not available yet, so the client says so in plain words and leaves the desktop alone.

On Wayland, keyboard and mouse control is not available. Canopy can connect and reply in writing. An X11 session is the Linux path that can receive input, and even there an action waits until the target and the result can be checked.

Use `canopy-linux` or `canopy-windows.exe`. Each operation runs alone. Listing does not create files.

```sh
canopy-linux --frame-recipients list
canopy-linux --frame-recipients grant openai
canopy-linux --frame-recipients revoke openai
```

The grant example acknowledges **OpenAI** as an allowed hosted screen recipient. Grant only the services you intend to receive screen data. The other supported direct services are **Anthropic** (`anthropic`) and **Google Gemini** (`gemini`). A grant does not enable capture, change a provider, authorize desktop actions, or configure billing. Custom endpoints, unknown services and brokers with unresolved upstream recipients are unsupported.

## Saved permissions

Each explicit grant creates one versioned marker named after the service ID in `$HOME/.canopy-frame-recipients` on Linux or `%USERPROFILE%\.canopy-frame-recipients` on Windows. The directory and files use owner-only permissions on Linux and inherit the Windows profile's access controls on Windows. Use a private user profile. No credentials, routes, models, session identifiers, transcripts or frames are stored. The client refuses linked store entries, malformed markers and unreadable permissions. Revoke and grant again to replace a damaged regular marker. Revocation takes effect at the next check and cannot retract earlier disclosures.

## Runner contract

`SessionRunner::poll_frame` starts blocked. A future trusted session integration must supply an expected `FrameRoute`, the user's `RecipientStore` and a fresh route lookup with `bind_frame_route`. Supply the full configuration digest and every known direct hosted recipient, including fallbacks. Only use `verified_local` for positively verified local execution without hosted fallback. A loopback URL or empty provider list cannot establish local inference. If route identity, endpoint ownership or the complete recipient list is uncertain, return `None`.

Before reading the active window, accessibility tree or pixels, each poll compares the current route with the bound route and checks every required acknowledgment. A missing or changed route or failed acknowledgment disarms the binding. Check the route again before rebinding. Recipient grants can be reused across sessions but a route binding exists only in memory. Existing Privacy Shield and frame deduplication checks still apply. The runner returns a frame decision. Any future transport must independently revalidate the route and permissions before sending data.

Run the offline tests from `clients/` with `cargo test --offline -j 1 -p canopy-client-core -p canopy-linux -p canopy-windows`. The tests use a fake capture backend and temporary profiles.
