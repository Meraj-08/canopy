# Desktop benchmark · December 16, 2026

For the separate supervised release, interruption and matched trials, see
the [run sheet](../docs/results/README.md) and
[observer instructions](../benchmarks/acceptance/README.md).
The Skydive walkthrough stays outside the 180 matched attempts.

Scope follows the supplied walkthrough summary and the [published chapter list](https://gridvids.com/varun-mayya/openai-skydive-live-demo-use-cases) for the [first 12 minutes](https://www.youtube.com/watch?v=nZ7w6HxRoNU). The benchmark substitutes Hindi for Kannada. The video itself was unavailable for frame-by-frame review. See [the gap analysis](benchmark.md) for the remaining work.

With CANOPY_WEB_SMOKE, CANOPY_DOCUMENT_TEST and CANOPY_VISION_TEST enabled, 90 tests passed on the development Mac. The bundled demo and Field Notes smoke tests passed separately. Local mock servers accepted valid plans and verified that both model adapters reject redirects, oversized responses and unsupported instructions. Actual Ollama and LM Studio inference remains untested.

| Chapter | Working path | Verified | Remaining |
| --- | --- | --- | --- |
| 0:37 · Computer control | Reviewed commands for 17 named apps, display selection, minimization and quadrants | Hindi text activated Calculator and English text activated TextEdit. A live TextEdit run found a 39-point height discrepancy. Changed the resize order and added a regression test. | Recheck placement after renewing Accessibility for the new signature. Chrome profile selection and Codex targeting remain unsupported. |
| 0:56–3:51 · Web | WebKit board, search links, local notes, challenge detection, zoom and page-value extraction | Opened the Web tab and verified the live Bengaluru–Mysore ixigo page, its title count and 125% zoom. Tested other extraction rules with sample text. | Verify live route, weather and view count. Browser panes do not arrange actual Chrome and Apple Notes windows. |
| 3:53 · Rock paper scissors | Local camera, finger count, stability filter, three-second round and emoji reveal | Opened game UI. Synthetic landmarks covered gestures, thumb, ambiguity and scoring. | Real hands on webcam and external Photo Booth interaction |
| 5:21 · Photoshop poster | Region capture, local cutout, two-line titles, fonts, tracking, split lighting and layered script export | Ran Vision on original artwork, rendered a composite, verified exported assets and tested script logic with a mock. | Interactive Meet capture, external image generation, Bungee availability, actual Photoshop execution and editable gradient masks |
| 10:18 · Hindi commands | Apple Speech or optional local Whisper, editable suggestion, review before Run | Typed command, speech state tests and six synthesized commands | Real voices across accents, noisy inputs and mixed-language commands |

## Local Hindi baseline

The bundled whisper.cpp v1.7.6 base model with the constrained Hindi vocabulary matched **3 of 6** generated clips exactly. These phrases were used during development, so this is not an independent accuracy estimate. The same constrained vocabulary can cause a wrong but plausible suggestion. The app never automatically runs transcripts.

| Generated phrase | Observed suggestion |
| --- | --- |
| कैलकुलेटर खोलो | कैलकुलेटर खोलो |
| सफारी खोलो | सफारी खो |
| पोस्टर बनाओ | पोस्टर बनाओ |
| क्रोम खोलो | नोट्स को बीच मे |
| गेम खोलो | गेम खोलो |
| नोट्स खोलो | नोट्स को बी |

## Desktop workflow benchmark

[Raw local receipts](../benchmarks/desktop-2026-12-16.json) from three consecutive rounds in the release build. These measure the engine after review. The scenarios used actual Calculator, TextEdit and WebKit with a live ixigo page. The Hindi command was provided as text. Accessibility was unavailable so window observations used stable visible bounds. TextEdit verification included file identity and bytes, URL delivery and foreground app. The focused document was unconfirmed.

| Scenario | Matched | Median ms | Slowest ms |
| --- | ---: | ---: | ---: |
| Activate Calculator, inspect, skip duplicate launch | 3/3 | 224 | 762 |
| Reject TextEdit inspection while Calculator is active, zero writes | 3/3 | 0 | 0 |
| Draft Hindi text, inspect TextEdit, activate Calculator and inspect | 3/3 | 784 | 811 |
| Activate Calculator, look up trains, save evidence and inspect TextEdit | 3/3 | 2,425 | 3,674 |

A zero measures less than one millisecond. Three observations per scenario are useful regression checks with little statistical power. Other web routes and cross-process Accessibility controls still need separate live evaluation.

## Reproduction

Run the commands in [the README](../README.md). The speech quality script reports exact matches and returns failure on any mismatch. The application smoke test and unit suite exercise different behavior. Successful unit tests alone do not establish recognition quality or native app compatibility.

## December 17 document milestone

The live suite passed 120 tests. A new bilingual TextEdit draft opened in Preview as a one-page PDF and PDFKit verified selectable text. The denial test confirmed a blocked Preview read issued zero downstream actions. The signed build did not have Accessibility permission, so focused-document identity, positive AX reading and cross-process placement remain unverified.

The [two desktop benchmark attempts](../benchmarks/desktop-2026-12-17.json) matched seven of eight scenarios. The first online train lookup stopped after 11.244 seconds with an uncertain outcome and no draft step. The redacted receipt does not identify the underlying site or networking error. A separate cancellation run stopped before writing and then successfully saved fresh ixigo data. The second benchmark matched all four scenarios. This is evidence of an intermittent failure, and the second attempt does not erase it.

## December 17 preflight and planner milestone

All 132 Swift tests passed with live document, Vision and WebKit checks enabled. The preflight smoke test identified missing Accessibility without a prompt and left the foreground application unchanged. Execution then activated Calculator, inspected it, created a private TextEdit draft and exported it to Preview. The document smoke test checked that a denied read produced a permission diagnostic with zero downstream actions.

Two local HTTP fixtures emulated the configured Ollama and LM Studio endpoints. Each received four requests. The app rejected a truncated completion, an oversized plan and an unsupported action. It presented the valid Hindi and English plan for review, then executed the fixed Calculator test after a separate run request. No installed model was evaluated.

## December 17 Guide and run history milestone

All 136 Swift tests passed with live document, Vision and WebKit checks enabled. Guide displayed the independent cursor on Calculator while the foreground process remained unchanged. Switching to Finder cleared the cursor. A second Guide attempt for the now-inactive Calculator left the cursor hidden. Both Guide attempts left action receipts unchanged.

The archive smoke test ran Calculator, reopened the receipt through a new archive instance and cleared the test archive. Preflight again led to a real Calculator, TextEdit and Preview run. All four desktop benchmark scenarios matched in one round including live ixigo. Accessibility-dependent placement and controls remain unverified. Guide used the visible-window fallback. System speech has not been checked by listening.
