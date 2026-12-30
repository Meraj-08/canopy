# Canopy Privacy

This document describes what leaves your Mac for each Canopy feature. Canopy has no accounts, no analytics or telemetry server, and no background update checks by default.

## Local-only enforcement and network boundaries

- **App-to-helper communication stays on this Mac:** Canopy communicates with its local helper process strictly over loopback on this Mac, authenticated with a temporary per-launch session key.
- **Keep everything on this Mac:** When this setting is on, Canopy blocks all non-loopback hosts and rejects redirects away from this Mac.
- **Approved online hosts:** Canopy allows connections only to the API hosts for OpenAI, Anthropic, Google Gemini, and OpenRouter.
- **Model connections:** During a task Canopy can keep one connection to the online model you chose open between steps. It is used only for that session, company and key, keeps no cookies, and carries nothing while idle. It closes on Stop, when the session ends, when you change the model or key, and after 20 seconds without use. Canopy does not open it before a request needs a model.
- **No off-device telemetry:** Timing, Activity, and readiness records stay on your Mac. Each Activity record stores only the task's finish time (whole seconds) and timing/outcome details in Application Support, shown only in Activity details, with no task text or screen content, and is removed when you clear history. The readiness file stores only status fields and excludes prompts, goals, screen text, paths, endpoints, app identifiers, credentials, audio, and images.

## What leaves your Mac, by feature

| Feature | Leaves the Mac? | Exact destination | What is sent |
| --- | --- | --- | --- |
| **Direct commands (no model)** | **No** | None | Nothing. App launching, window arrangement, scrolling, and direct actions run locally on this Mac. |
| **Local AI models** (Ollama, LM Studio, vLLM) | **No** (loopback only) | Local server on this Mac (`127.0.0.1`) | Your request and local UI context stay on this Mac. Models tagged as cloud or remote are filtered out. |
| **Online models via API key** (Act / task planning) | **Only when selected** | OpenAI, Anthropic, Google Gemini, DeepSeek, your chosen compatible server, or OpenRouter (plus OpenRouter's downstream model host) | Test and use sends the entered key and a fixed test sentence to the displayed destination. Tests may be billed. The key is saved in login Keychain only after verification. The custom server address, model and estimated prices are saved in preferences. Keep secrets out of those fields. With sharing off: your request, the app's identifier, and basic names of buttons and fields — **not** link, tab, or menu names, list rows, text on screen, field contents, or pictures. DeepSeek and compatible servers receive only the request, app identifier and basic control names. Extra sharing of screen text, pictures and app notes is unavailable for those destinations. For other providers, optional user-authored app notes are sent only if you explicitly select them. Your API key authenticates the request. |
| **Window sharing (extra screen details and pictures)** | **Off by default; only when opted in and eligible** | Same active online model company above | Pictures of the bound window are sent **only** when you turn window sharing on, the bound window is still in front, and no password or secure field is present. While Pip works on a request, it sends a new picture after each step, and when the window visibly changes, at most about one a second. Stopping Pip or turning sharing off ends this at once. If a password or private field appears, or the buttons and fields change, Pip checks the window again before it sends another picture. OpenAI, Anthropic and Google models can also get up to two earlier pictures of the same window from that request. Pictures stay in memory and are never saved. If a secure field or ambiguous window is detected, neither the picture nor that observation's UI text is sent. |
| **Live view** | **Off by default; needs an OpenAI API model and window pictures on for OpenAI** | OpenAI (`gpt-realtime-2.1`, `api.openai.com`) | The same pictures of the same window as window sharing, plus your request, how many steps are done, the kind of action in progress, and questions you type about the running task with your last few questions and answers and the names of buttons they mention. No microphone audio. One connection stays open during a task and closes on Stop, a pause, a private field, a different window, withdrawn sharing or the end of the task. Questions and answers are kept in memory only and are not saved in History. If live view is unavailable, the question goes to your main model instead. |
| **Connected plans** | After you approve the model | OpenAI through Codex or Google through Antigravity | Checking sign-in requests account status. Testing sends a fixed sentence. Tasks send requests and permitted context. Provider usage limits and possible extra charges apply. Canopy cannot check or cap plan charges. Grok and Claude Code plans are unavailable. |
| **Watch mode** | **No** | None | Reads status text in one open window locally on this Mac for up to 10 minutes. |
| **Guide mode (on-screen steps)** | **No** (local steps) | None | Local guidance overlays and step checks run on this Mac without clicking or typing. |
| **Guide: Ask for a hint** | **Only when you click Send** (hidden when local-only is on) | Google Gemini (`gemini-3.5-flash-lite`) | **Only** the single typed question (up to 512 bytes), capped at US$0.25. No microphone audio, screen pictures, files, or history are sent. |
| **Live voice guiding** | **Disabled** | None | Not available in the app; audio output is disabled. |
| **Voice typing: Apple Speech** | **No** | None | Uses on-device Apple Speech recognition only and refuses if on-device recognition is unavailable. |
| **Voice typing: Whisper** | **No** | None | Records up to 30 seconds locally to a temporary audio file and transcribes on this Mac using `whisper-cli`. |
| **Whisper model download** | **Only when you choose to download a model** | Hugging Face (`huggingface.co`, pinned `ggerganov/whisper.cpp` models) | Downloads verified GGML model weights without cookies or credentials and checks exact size and SHA-256. No audio or user data is sent. |
| **Open at login** | **No** | None | Uses macOS login-item management locally only when you toggle it. |
| **Updates** | Manual checks or opt-in checks on launch or activation at most daily. Local-only mode pauses updates. | GitHub Releases (`api.github.com`, `github.com`, `release-assets.githubusercontent.com`) | Cookie-free release lookup with a fixed app name. Opting in allows download on quit. Asset requests reveal the selected release and CPU architecture. No install ID, task data or credentials are sent. macOS may check Apple trust services when assessing signatures. |
| **Activity details** | **No** | None | Stores each task's finish time (whole seconds) locally in Application Support, shown only in Activity details, with no task text or screen content. Clearing history removes it with the record. |
| **Copy a problem report (Advanced)** | **No** | None (clipboard / local view only) | Allowlist-only status fields. Explicitly excludes tasks, goals, screen content, paths, endpoints, app identifiers, credentials, audio, and images. |
| **Claude Code Agent SDK (personal debug builds)** | **Off until selected in Models** | Anthropic API through local Claude Code | Uses the selected Anthropic API key and API billing. Sends the same permitted task text, transcript and optional image as the selected Sonnet planner, plus SDK instructions and a proposal tool. Disconnect in Models to stop and deselect it. |
| **External AI tools / Claude Code (Advanced)** | **Off by default; local socket only** | Local Unix socket on this Mac | Exposes paired Canopy tools to your own local Claude Code installation only when you enable it. This Advanced handoff never passes Canopy’s Keychain API keys to Claude Code. An agent you allow to observe can read its current task's steps and results. It can read up to 12 control names from one window only after you share that named window in the command panel. The agent may pass what it reads to its own online model. |

## Reading rows and text

- Rows and visible text are read when text sharing is on for a model that may get the window, or when everything stays on this Mac. Otherwise they are not read. Paired agents never get them this way.
- What you are typing, and the contents of fields, are not read for this. When a document is in the window, the text is marked as partly read. In supported apps, text sharing without pictures can also send an excerpt of the document in view.
- If a code, password or key may be in the rows or text, that text is held back, and the rows too if it is in them. If it is in the window's own controls, the whole window is held back.
- Windows of known password managers are never read or pictured, in any version. An unknown password manager is not on that list, but password fields still block its window.
- Once Pip has read the screen, typing into a web page and following links ask first for the rest of that task.
- The names of selected rows are left out of the receipts used to check a result.

## What we do not claim

- Canopy cannot verify what third-party local servers (if you configure a remote proxy inside Ollama, LM Studio, or vLLM) or external tools you enable separately (such as Claude Code) send once you choose to use them.
