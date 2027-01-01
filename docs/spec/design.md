# Canopy Design System & Visual Specification

**Scope:** Design reference for Canopy (macOS SwiftUI app + Python brain). Grounded in inspection of commit `33eb69b:Sources/Canopy/...` and `24eb293:Sources/Canopy/PipWatch*.swift`. No Swift code changes in this document.

---

## 1. Critique: Why `33eb69b` Looks Like an MVP

Inspecting the existing UI in `Sources/Canopy/` reveals six systemic issues that make the app feel like an engineering prototype rather than a cohesive macOS product:

1. **Four competing visual identities & two incompatible Pip renderers:**
   - `CanopyMascot.swift` draws a flat orange-peach cloud (`#FFEDCA` → `#F0704A`) inside a vivid cobalt rounded square (`#305CF7` → `#122BB0`), while `CanopyHUDCloud.swift` (`CloudBody`) draws a rich volumetric peach-coral-lavender cloud (`#FFD9B9` → `#FA777E` → `#9D7FC1`), `OnboardingView.swift` uses `#1557D8` / `#428AFF`, `WorkspaceColors` in `WorkspaceView.swift` uses cyan/teal (`#056B99` / `#63BFEE`), and `MenuBarPopoverView.swift` uses a green SF Symbol leaf (`leaf.fill`, `.green`).
   - Result: onboarding, the floating HUD, the workspace window, and the menu bar popover look like four different apps stitched together.

2. **Onboarding is a Freefall-derived developer wizard (`OnboardingView.swift`, `Setup*.swift`):**
   - `OnboardingView.swift` carries Freefall's layout DNA (a 150pt top `SetupHero` banner, 5-tab progress strip, vertical `ScrollView` inside a 540×690 sheet, crowded 4-button footer with `Back`, `Return to Assistant`, `Skip`, `Continue`).
   - `SetupAgentPage.swift` and `SetupModelRecommendation.swift` expose raw routing internals: `"Offline practice"` (`fake:demo`), `Planning` / `Vision` / `Verification` role pickers, `providerSpec` strings, `Other Keychain credentials` (`GEMINI_API_KEY` env var names), and `BrainIntegrationMode`. Subscription CLIs (Codex, Claude, Gemini, Grok) are missing from first-run detection.
   - `SetupSharingPage.swift`, `SetupVoicePage.swift`, and `SetupPracticePage.swift` force 5 pages of reading and scripted toy practice before a user can run one real task on their Mac.

3. **Settings is a flat 500×520 developer `Form` (`SettingsView.swift`, `PlannerModelPicker.swift`):**
   - Uses a single scrolling grouped `Form` instead of a proper macOS sidebar (`NavigationSplitView`).
   - Exposes internal terminology directly to users: `"Integration Direction"`, `"Provider Chain"` (`fake:demo`), `"Approved Route Digest"` (12-char hash + `"Clear"`), `"Variable"` env-var picker, `"Session BudgetGuard Cap"`, `"Start local Canopy Brain automatically"`, `"Allow Drive mode (real mouse & keyboard)"`, and `"Dry run"`.

4. **Command Panel (`CanopyHUD.swift`, `LiveCommandPanel.swift`) lacks hierarchy and clarity:**
   - Everything inside `LiveCommandPanel` (`WrittenHintPanel`, `PipWatchPanel`, `LiveCommandStatus`, `AppNotesReviewView`, `draft.notice`, `voiceStatus`) stacks as unstyled `.caption` / `.callout` lines with `spacing: 5`.
   - Mode labels (`"Preview"`, `"Guide"`, `"Background · Act in target"`, `"Drive · Allow focus changes"`) expose implementation mechanics instead of clear user intent (`Act`, `Guide`, `Watch`).
   - `PipWatchPanel` (`PipWatch.swift`) is hidden inside the `...` options menu, shows raw bundle IDs (`com.apple.dt.Xcode`), and renders watching/finished states as bare one-line `HStack`s with no progress indicator or summary card.

5. **Approval Cards (`EditReviewPanel.swift`) read like raw debug dialogs:**
   - Plain `VStack`s (`460×335` or `540×510`) print raw strings like `"Field #\(editorRef) · \(editorRole) · \(editorLabel)"` and `"com.apple.TextEdit · window 1234"` in monospaced text, draw stark yellow/black rings, and show static `"Expires in 30 seconds"` text instead of a visual countdown bar, clear risk tiering, and structured target context.

6. **No honest empty / no-model state & generic chat-clone workspace:**
   - Defaulting `providerChain` to `"fake:demo"` hides the real unconfigured state behind scripted fake responses. Without `fake:demo`, there is no designed "No model connected" state guiding the user to connect a real model.
   - `WorkspaceView.swift` mimics a generic web chat UI (teal/gray rounded-18 bubbles) rather than a desktop-action workspace with clear step receipts, target app badges, and Watch/Guide/Act clarity.

---

## 2. Brand Identity: "Quiet Sky, Warm Cloud"

Canopy is a native macOS desktop companion centered on **Pip, the small cloud**.

- **Core visual tension:** Ultra-calm, neutral, macOS-native frosted glass and slate surfaces ("Quiet Sky") so **Pip's warm apricot-coral-lavender cloud** ("Warm Cloud") feels alive, unmistakable, and approachable without ever looking toy-like or cartoonish.
- **Distinct from Freefall:**
  - **No 150pt gradient hero banners** in onboarding. Pip appears inline at natural scale (`64×48` in onboarding, `56×42` above the command panel, `28×21` in headers/history) against a subtle ambient radial sky halo.
  - **No cobalt-and-orange wizard cards or 5-bar step strips.** Onboarding uses a clean macOS sheet (`580×500` pt) with minimal header step pills (1–4) and generous whitespace.
  - **Unified Accent:** Replace cobalt `#1557D8`, Workspace cyan `#056B99`, and MenuBar `.green` with **Canopy Sky** (`#1D6FE8` Light / `#4B94FF` Dark) as the sole interactive accent, paired with Pip's unified volumetric cloud palette.
  - **Three User-Facing Modes:** **Act** (runs reversible steps, asks before risky ones), **Guide** (highlights and explains step by step without clicking), **Watch** (observes an ongoing export, download, or build and notifies on completion/failure).

---

## 3. Design Tokens (Light & Dark)

### 3.1 Colour Tokens

All text/surface pairings meet or exceed **WCAG 2.1 AA** (≥ 4.5:1 normal text, ≥ 3:1 large text and UI borders/controls).

| Token | Light Mode | Dark Mode | Usage & Contrast Note |
| :--- | :--- | :--- | :--- |
| `bg.canvas` | `#F4F5F8` | `#15171C` | Window & Settings detail background |
| `bg.sidebar` | `rgba(234, 237, 243, 0.78)` | `rgba(22, 24, 30, 0.84)` | Settings / History sidebar (vibrancy behind) |
| `bg.surface` | `#FFFFFF` | `#1E2128` | Cards, grouped rows, approval window base |
| `bg.surfaceElevated` | `rgba(255, 255, 255, 0.86)` | `rgba(30, 33, 41, 0.86)` | Floating Command Panel (with blur) |
| `bg.well` | `rgba(15, 23, 42, 0.045)` | `rgba(255, 255, 255, 0.055)` | Recessed containers, code/diff wells, segmented track |
| `bg.hover` | `rgba(15, 23, 42, 0.06)` | `rgba(255, 255, 255, 0.08)` | Row & ghost button hover |
| `border.subtle` | `rgba(15, 23, 42, 0.09)` | `rgba(255, 255, 255, 0.09)` | Card & row hairlines |
| `border.strong` | `rgba(15, 23, 42, 0.16)` | `rgba(255, 255, 255, 0.16)` | Floating panels, inputs, focusable borders |
| `border.specular` | `rgba(255, 255, 255, 0.85)` | `rgba(255, 255, 255, 0.12)` | Top 1px inner rim on floating glass panels |
| `text.primary` | `#11141A` | `#F2F4F8` | Headings, body copy (16.5:1 / 15.8:1 on surface) |
| `text.secondary` | `#4F5868` | `#A1AAB9` | Subtitles, metadata, descriptions (6.7:1 / 6.9:1) |
| `text.tertiary` | `#687283` | `#7E8798` | Timestamps, keyboard hints, placeholders (4.6:1 / 4.6:1) |
| `accent.primary` | `#1D6FE8` | `#4B94FF` | Primary buttons (`#FFFFFF` on `#1D6FE8` = 4.68:1; `#0B1526` or `#FFFFFF` on `#1D6FE8` button fill in dark) |
| `accent.buttonFill` | `#1A66D9` | `#2573EA` | Primary CTA fill (`#FFFFFF` text ≥ 4.8:1 in both modes) |
| `accent.tint` | `rgba(29, 111, 232, 0.10)` | `rgba(75, 148, 255, 0.16)` | Selected row, active pill, soft highlight |
| `status.local` | `#14804A` | `#34D38B` | Local-only privacy, Verified, Ready |
| `status.localBg` | `rgba(20, 128, 74, 0.10)` | `rgba(52, 211, 139, 0.14)` | Local / Verified pill fill |
| `status.caution` | `#B45309` | `#FBBF24` | Approval needed, Uncertain, Review |
| `status.cautionBg` | `rgba(180, 83, 9, 0.10)` | `rgba(251, 191, 36, 0.14)` | Approval / Caution banner fill |
| `status.danger` | `#C82333` | `#F87171` | Stop, Irreversible action, Blocked, Failed |
| `status.dangerBg` | `rgba(200, 35, 51, 0.10)` | `rgba(248, 113, 113, 0.15)` | Destructive / Error pill & tint |

#### Pip Cloud Palette (Unified across all views — Light & Dark)
Retire `CanopyMascot`'s orange-on-blue square. Every surface uses the unified volumetric Pip cloud:
- `pip.crownLight`: `#FFFDF8` → `#FFE6CE`
- `pip.bodyWarm`: `#FFBD95` → `#FDA085` → `#FA7980`
- `pip.bounceCool`: `#D478A3` → `#9E82C4` → `#636DC9`
- `pip.ink`: `#261C20` (eyes, brows, mouths)
- `pip.frame`: `#4D2436` (working spectacles frame)
- `pip.headphoneWarm`: `#FF9E3D` / `#D5471B` (listening earcups), `#667588` (band)
- `pip.halo`: `rgba(75, 148, 255, 0.18)` (soft ambient glow behind Pip, subtle in light, luminous in dark)

---

### 3.2 Typography Scale (SF Pro / System)

Use `-apple-system, BlinkMacSystemFont, "SF Pro Text", "SF Pro Display"` (`Font.system` in SwiftUI). Tabular numerals (`font-variant-numeric: tabular-nums`) are required for all timers, counts, percentages, and history timestamps.

| Token | Size / Line Height | Weight | Tracking | Usage |
| :--- | :--- | :--- | :--- | :--- |
| `type.titleLarge` | `22pt / 28pt` | `700 (Bold)` | `-0.35px` | Onboarding step titles, Empty state headline |
| `type.titleMedium` | `17pt / 22pt` | `600 (Semibold)` | `-0.2px` | Settings pane title, Approval card title |
| `type.headline` | `14pt / 19pt` | `600 (Semibold)` | `-0.1px` | Card headers, Section titles, Provider names |
| `type.body` | `13pt / 18pt` | `400 (Regular)` | `0` | Primary body text, descriptions, composer input |
| `type.bodyMedium` | `13pt / 18pt` | `500 (Medium)` | `0` | Button labels, row titles, mode pills |
| `type.callout` | `12pt / 16pt` | `400–500` | `0` | Secondary helper copy, step descriptions |
| `type.caption` | `11pt / 14pt` | `500–600` | `+0.1px` | Badges, status chips, keyboard shortcuts |
| `type.mono` | `12pt / 17pt` | `400 (SF Mono)` | `0` | Exact typed text or shell/file preview inside approval diffs only (never raw bundle IDs in primary UI) |

---

### 3.3 Spacing & Layout Grid (4pt Base)

- `space.1` = `4pt` (tight inline icon-to-text gap)
- `space.2` = `8pt` (control group gap, compact row padding)
- `space.3` = `12pt` (between cards, standard form vertical spacing)
- `space.4` = `16pt` (card internal padding, section spacing)
- `space.5` = `20pt` (window/sheet horizontal padding)
- `space.6` = `24pt` (onboarding content margin, major group breaks)
- `space.8` = `32pt` (empty-state vertical rhythm)

**Canonical Window & Panel Dimensions:**
- **Onboarding Sheet:** `580 × 500` pt (fixed calm height, no vertical scrollbar needed on standard steps).
- **Command Panel (Expanded):** `420` pt wide, `max-height: 540` pt (Pip `56×42` centered `6pt` above panel).
- **Approval Card (Floating Non-Activating):** `440` pt wide (`480` pt when showing a screenshot crop), height hugs content up to `500` pt.
- **Settings Window:** `740 × 540` pt (`200` pt translucent sidebar + `540` pt scrollable detail pane).
- **History / Workspace Window:** `860 × 580` pt (`220` pt sidebar + `640` pt centered content column).

---

### 3.4 Corner Radius Tokens (Concentric Nesting)

Maintain concentric spacing: `outerRadius = innerRadius + padding`.

| Token | Radius | Usage |
| :--- | :--- | :--- |
| `radius.pill` | `9999px` | Mode pills, status badges, Stop pill, shortcut chips |
| `radius.xs` | `6pt` | Keycaps, compact icon wells, inline tags |
| `radius.sm` | `8pt` | Standard buttons, sidebar rows, text inputs |
| `radius.md` | `12pt` | Inner cards, permission tiles, provider rows |
| `radius.lg` | `16pt` | Approval card container, Watch summary card, callouts |
| `radius.xl` | `20pt` | Floating Command Panel (`padding 8` → inner composer `12pt`) |

---

### 3.5 Material, Elevation & Border Tokens

- **Floating HUD / Command Panel & Approval Card:**
  - Light: `bg.surfaceElevated` + `backdrop-filter: blur(28px) saturate(180%)`, `1px solid border.strong`, top inner specular `inset 0 1px 0 rgba(255,255,255,0.85)`, shadow `0 18px 44px rgba(15, 23, 42, 0.14), 0 2px 8px rgba(15, 23, 42, 0.06)`.
  - Dark: `bg.surfaceElevated` + `backdrop-filter: blur(28px) saturate(180%)`, `1px solid border.strong`, top inner specular `inset 0 1px 0 rgba(255,255,255,0.12)`, shadow `0 22px 52px rgba(0, 0, 0, 0.55), 0 2px 10px rgba(0, 0, 0, 0.32)`.
  - Reduce Transparency fallback: 100% opaque `bg.surface` (`#FFFFFF` / `#1E2128`), `1px solid border.strong`.
- **Window Cards (Settings / Onboarding):** Flat crisp `1px solid border.subtle` with `0 1px 2px rgba(0,0,0,0.04)` in light mode, zero drop-shadow in dark mode (depth via surface luminance step `#15171C` → `#1E2128`).

---

### 3.6 Iconography Tokens

- **System:** SF Symbols 5+ only (never mix emoji with SF Symbols in UI chrome).
- **Weights:** `medium` (`500`) for navigation/toolbar icons; `semibold` (`600`) inside 11–12pt status pills and primary action circles.
- **Sizes:** `13pt` inside 28×28 icon buttons; `15pt` in sidebar rows; `18pt` inside 34×34 rounded-square feature/permission tiles.
- **Mode Icons:** Act = `bolt.fill` / `cursorarrow.click.2`, Guide = `hand.point.up.left.fill`, Watch = `eye.fill`.
- **Destination Icons:** Local (on this Mac) = `desktopcomputer` or `lock.shield.fill` (`status.local`); Online model = `cloud.fill` (`accent.primary`).

---

### 3.7 Motion Tokens

| Token | Duration / Curve | Behavior | Reduce Motion Fallback |
| :--- | :--- | :--- | :--- |
| `motion.micro` | `120ms cubic-bezier(0.2, 0, 0, 1)` | Button press, hover tint, focus ring | Instant state change (`0ms`) |
| `motion.panel` | `240ms spring(0.86, 0.24)` | Command Panel expand/collapse (`scale 0.96 → 1`, `y +6px → 0`, opacity) | `120ms` opacity crossfade only |
| `motion.pipFloat` | `3.4s ease-in-out infinite` | Idle subtle `±1.5pt` vertical float, occasional blink every `3.5–4.2s` | Disabled; static centered neutral pose |
| `motion.watchPulse` | `1.8s ease-in-out infinite` | Soft breathing opacity (`0.4 → 1.0`) on active Watch indicator dot | Static solid indicator dot |
| `motion.countdown` | Linear 30s (`width: 100% → 0%`) | Approval card 30s expiration progress bar | Updates in 1s discrete numeric steps + bar |

---

## 4. Component Rules

### 4.1 Buttons
- **Primary CTA:** `height: 32–36pt`, `padding: 0 16pt`, `radius.sm (8pt)`, `fill: accent.buttonFill`, `#FFFFFF` `13pt semibold`. Hover lightens 6%; pressed scales `0.985` (unless Reduce Motion).
- **Secondary Button:** `height: 32–36pt`, `padding: 0 14pt`, `radius.sm`, `fill: bg.surface` (Light) / `rgba(255,255,255,0.08)` (Dark), `1px solid border.strong`, `text.primary`.
- **Destructive / Stop Button:**
  - Inline active panel: high-visibility `status.dangerBg` fill with `status.danger` border & crisp stop square + `"Stop"` label + `Esc×2` keycap hint. Never hidden behind a secondary menu.
  - Settings destructive actions (e.g., Clear History): secondary button with `status.danger` label and confirmation sheet.
- **Icon Button:** `28×28pt` hit target (min `28×28`, `32×32` in composer), `radius.sm`, transparent rest state, `bg.hover` on hover.

### 4.2 Rows (Settings, Permissions, History)
- **Standard Settings Row:** `min-height: 44pt`, `padding: 10pt 14pt`, left title + concise 1-line subtitle (`text.secondary`), right-aligned single control (toggle switch, pop-up menu, or action button). Separated by `1px solid border.subtle` inset `14pt` from left.
- **Provider / Model Row:** `min-height: 54pt`, provider badge (`32×32`), friendly name (`Ollama · Qwen 3`, `Codex`, `Gemini`, `Grok`), origin pill (`On this Mac` / `Sign-in on this Mac` / `API Key`), readiness pill (`Ready` / `Allow status check` / `Needs sign-in` / `Unsupported`), trailing `Use`, `Check status`, or radio checkmark. Recommendations and availability come strictly from `canopy_brain.connections` (local verified models first, then approved subscriptions; `claude-code` is never shown as recommended or ready because it is `unsupported`). Never show `"CLI"` or raw `providerSpec` / env var strings outside `Advanced`.
- **Permission Row (Onboarding):** Exactly 2 rows — `Accessibility` and `Screen Recording`. Each row shows icon tile, plain reason (`"Lets Pip click and type in apps you approve"` / `"Lets Pip see the active window when you ask"`), current status pill (`Allowed` / `Not allowed`), and a single `Allow in System Settings` button on the active missing row.

### 4.3 Cards
- **Privacy Disclosure Callout (Inline & Settings):** `radius.md`, `accent.tint` or `status.localBg` fill, `3pt` vertical inset accent bar on leading edge, **one clear sentence** matching the approved privacy rule: by default, an online model receives **only your request and the names of buttons and fields** — **not** file names, note names, page text, or screenshots (which are separate switches, off by default, with the recipient named). Local models keep everything on this Mac.
- **Receipt / Step Card (History & Running):** `bg.surface`, `1px solid border.subtle`, `radius.md`, `14pt` padding. Header: target app icon + friendly app name + mode pill + timestamp (`tabular-nums`). Body: concise step checklist with `Verified` / `Refused` / `Uncertain` icons.

### 4.4 Sidebars
- **Settings Sidebar:** `200pt` fixed width, `bg.sidebar`, `12pt` padding, `28pt` row height, `radius.sm`. Seven plain-English sections:
  1. `General` (`gearshape`)
  2. `Models` (`cpu`)
  3. `Privacy` (`hand.raised.fill` / `lock.shield`)
  4. `Safety` (`shield.lefthalf.filled`)
  5. `Voice` (`mic.fill`)
  6. `History` (`clock.arrow.circlepath`)
  7. `Advanced` (`wrench.and.screwdriver` — separated by hairline divider; holds diagnostics, MCP server pairing, developer flags).
- **Workspace / History Sidebar:** `220pt` width, `New Task (⌘N)` top button, search input, grouped chronologically (`Today`, `Yesterday`, `Previous 7 Days`, `Older`), subtle running spinner on active task row.

### 4.5 Approval Card (Non-Activating Floating Review)
Must never steal keyboard focus from the user's target editor (`nonactivatingPanel`), yet must command unmistakable visual clarity:
- **Risk Tier Header:**
  - *Can be undone / Edit*: `accent.tint` badge (`Review edit`), Pip in `waitingApproval` pose.
  - *Can't be undone (Send, Delete, Pay, Password)*: `status.dangerBg` badge (`Can't be undone · Ask before continuing`) + explicit warning `"Canopy cannot undo this for you."`
- **Target Context Bar:** App icon + friendly app name + window title (no raw `pid` or `AXTextArea #4`).
- **Action Preview:** Plain-English action headline (`"Send email to Alex?"` or `"Replace selected paragraph in Notes"`), optional highlighted screenshot crop with clean `2pt` `accent.primary` / `#F59E0B` target ring, and scrollable monospace preview box for exact text.
- **Countdown & Actions:** Thin `3pt` animated 30-second countdown bar above the footer (`"Expires in 24s"` in `tabular-nums`), `Decline (Esc)` secondary button on left/trailing, `Allow once` primary button on far right.

### 4.6 Status Indicators
- **Mode Segmented Pill (Command Panel):** `[ Act | Guide | Watch ]` compact segmented pill (`radius.pill`). Active segment uses elevated `bg.surface` pill with `accent.primary` icon.
- **Model & Privacy Pill:** `[ ● Local · Qwen 3 ]` (green dot) or `[ ☁︎ Codex · Ready ]` (sky blue dot) or `[ ○ No model connected ]` (caution/muted dot). Live step counters and elapsed timers reflect only true runtime data (never display `"Step X of Y"` unless the total step count is known). Clicking opens quick model switcher / Connect flow.
- **Watch Live Strip:** Shows target app icon, job type (`Build`, `Export`, `Download`), live status read directly from the window (e.g., `"Compiling CanopyTests (68%)"`), elapsed time (`02:14 / 10:00`), and `"Stop watching"`.

### 4.7 Empty & Error States
- **No-Model State (Honest, Zero Mocks):** Never silently fall back to `fake:demo`. Show Pip (`noModel` pose — calm curious tilt), headline `"Pip needs a model to plan tasks"`, one-sentence explanation (`"Canopy never uses fake or scripted replies. Connect an AI sign-in on this Mac, a local model, or an API key to get started."`), primary `"Connect a model"` button (opens Models picker / onboarding step), and subtle `"Open Settings"` link.
- **Missing Permission State:** Inline `status.cautionBg` card naming the exact missing permission (`Accessibility` or `Screen Recording`), one plain sentence on why it is needed for this mode, `"Open System Settings"` primary button, `"Recheck"` button, and non-blocked mode hint (`"Typing or Watch still works"`).
- **Limit Reached or Offline State:** Inline `status.cautionBg` or `status.dangerBg` card with plain-English headline (`"Codex usage limit reached"` or `"You appear to be offline"`), honest next step (`"Switch to a model on this Mac, or try again later."`), and `"Use local model"` / `"Open Models"` actions.
- **Paused Task with Resume:** Shown in Command Panel when the user pauses a running task: displays completed steps vs remaining steps, inline edit box (`"Actually, …"` to adjust remaining steps), `"Stop"` (`Esc×2`), and primary `"Resume"` button.
- **First Mic Use Offer:** Shown inline only the first time the user activates the microphone: explains that spoken input supports English, Hindi, and Hinglish, audio stays on this Mac, and replies are always written, offering `Apple Speech (Built-in)` or `Download Whisper (148 MB, contacts Hugging Face once)` with `Keep typing` fallback.
- **Provider / Network Error State:** Plain-English title (`"Could not reach OpenAI"` or `"Ollama isn't running"`), specific actionable next step (`"Start Ollama on this Mac, or switch models in Settings."`), and `"Switch model"` / `"Retry"` buttons. Never print raw stack traces or JSON errors in primary UI.

---

## 5. Pip's Expressions & Usage Matrix

Unify `MascotExpression` (`Sources/CanopyCore/MascotExpression.swift`), `PipFace` (`Sources/CanopyOverlay/PipFace.swift`), and `PipMotionPortrait` (`Sources/Canopy/HUDPip.swift`) into **10 canonical expressions** on the single volumetric `CloudBody` silhouette (`56×42` base grid, scaled cleanly with vector/Canvas coordinates):

| Expression | Trigger State | Visual Geometry & Props | Motion (Normal vs Reduce Motion) | VoiceOver `accessibilityValue` |
| :--- | :--- | :--- | :--- | :--- |
| `idle` | Ready, awaiting input | Soft vertical oval eyes (`4×7.1`), gentle neutral gaze slightly right of center, no mouth | Gentle `±1.5pt` hover, blink every `3.5–4.2s` / Static centered | `"Ready"` |
| `listening` | Voice input active / mic armed | Copper-orange & steel over-ear headphones, wide bright eyes, gentle double-smile | Subtle head nod (`±2°`) synced to audio level / Static headphones | `"Listening"` |
| `thinking` | Waiting for planner first step | Raised right brow, upward-right gaze, 3 graduated blue-white thought bubbles | Thought bubbles scale in sequentially, `-4°` head tilt / Static bubbles | `"Thinking"` |
| `working` | Executing Act steps | Round wire spectacles (`#4D2436`) with white lens glint, focused eyes, tiny happy curve | Eyes scan left-right across lenses (`±1.6pt`) / Static spectacles | `"Working"` |
| `guiding` | Guide mode active | Attentive wide eyes, subtle upward-left glance toward target, soft open smile | Gentle lean toward target side / Static pose | `"Guiding"` |
| `watching` | Watch mode active | Calm half-focused eyes angled slightly downward at window, steady brow | Soft slow blink, steady gaze / Static steady gaze | `"Watching window"` |
| `waitingApproval` | Paused at Approval Card | Asymmetric raised brow, tilted curiosity, small expectant `"o"` / neutral mouth | Gentle `2°` tilt pulse / Static expectant pose | `"Waiting for your approval"` |
| `done` | Task / Watch finished | Happy upturned crescent eyes (`∩ ∩`), warm open smile with pink tongue tint, 2 white 4-point sparkles | Quick celebratory wink + bounce settle / Static smiling pose + sparkles | `"Finished"` |
| `blocked` | Error, blocked, missing perm | Angled concerned brows (`\ /`), downturned frown curve | Subtle shake on entry only / Static concerned pose | `"Needs attention"` |
| `stopped` | Esc×2 Stop / Cancelled | Calm closed horizontal eye lines (`— —`), flat neutral mouth | Smooth return to rest / Immediate static pose | `"Stopped"` |
| `noModel` | No AI model configured | Slightly smaller vertical eyes, gentle `?`-brow tilt, subtle dashed halo instead of solid | Slow idle breath only / Static pose | `"No model connected"` |

---

## 6. Accessibility Rules

1. **Contrast & Color Independence:**
   - Every text element ≥ 4.5:1 (`text.primary` > 15:1, `text.secondary` ≥ 6.5:1, `text.tertiary` ≥ 4.6:1).
   - Every interactive control border, switch track, and icon ≥ 3.0:1 against its adjacent background.
   - Status is **never** communicated by color alone: every status badge pairs color with a distinct SF Symbol (`checkmark.circle.fill`, `exclamationmark.triangle.fill`, `stop.circle.fill`, `lock.shield.fill`, `cloud.fill`) and explicit text label.

2. **Reduce Motion (`accessibilityReduceMotion`):**
   - Disables Pip's continuous `MovingPip` float, head-turn, blink loop, and Dock flight animation.
   - Replaces Command Panel spring scale/slide with a `120ms` opacity crossfade (or instant cut).
   - Stops Watch breathing dot animation (shows solid indicator).

3. **Reduce Transparency (`accessibilityReduceTransparency`):**
   - Replaces all `backdrop-filter` / `.regularMaterial` surfaces on Command Panel, Approval Card, and Sidebars with 100% opaque `bg.surface` (`#FFFFFF` Light / `#1E2128` Dark) and stronger `1px` `border.strong`.

4. **VoiceOver & Semantic Structure:**
   - Decorative Pip artwork inside banners or beside explicit status labels is `.accessibilityHidden(true)` so VoiceOver never reads redundant `"Canopy"` strings.
   - Interactive Pip HUD button announces: label `"Open Canopy"` / `"Collapse Canopy"`, value = current `accessibilityValue` from the expression table, custom actions `"Hide Assistant"`, `"Open Settings"`.
   - Live step progress and Watch updates carry `.accessibilityAddTraits(.updatesFrequently)`.
   - Onboarding steps expose `"Step X of 4: <Title>"` on the header container.

5. **Keyboard Navigation & Safety Shortcuts:**
   - **Global Emergency Stop:** `Esc` pressed twice (`Esc×2`) immediately halts Act/Guide/Voice and revokes permits, regardless of window focus.
   - **Panel & Dialog Keys:** Shows only the real shortcut registered on this Mac (`⌃Space`, or `⌃⌥Space` / `⌃⇧Space` fallback if taken; never a hardcoded unverified shortcut); `↩` or `⌘↩` submits goal; `Esc` declines an open Approval Card or collapses the Command Panel; `⌘N` starts a new task in Workspace; `⌘,` opens Settings.
   - **Focus Ring:** Every keyboard-focusable control renders a crisp `2pt` `accent.primary` outer ring (`offset: 2pt`) on `:focus-visible`. Approval cards stay `nonactivatingPanel` so they never steal focus from the target app's active selection, while still supporting `Esc` to decline and explicit click/shortcut to approve.
