# Desktop benchmark · December 16, 2026

Scope follows the [published chapter list](https://gridvids.com/varun-mayya/openai-skydive-live-demo-use-cases) for the [first 12 minutes](https://www.youtube.com/watch?v=nZ7w6HxRoNU). The benchmark substitutes Hindi for Kannada. The video itself was unavailable for frame-by-frame review. This is a coverage report, not a claim of Skydive parity.

| Chapter | Working path | Verified | Remaining |
| --- | --- | --- | --- |
| 0:41 · Computer control | Reviewed commands for 13 apps, follow-ups and bounded sequences | Typed Hindi activated Calculator. English activated TextEdit. Denied Accessibility prevented resizing. | Live microphone input and unrestricted natural-language control |
| 3:53 · Rock paper scissors | Local camera, Vision landmarks, stability filter, three-second round | Opened the game UI. Test landmarks covered all gestures, ambiguous samples and scoring. | Real hands on webcam |
| 5:21 · Photoshop poster | Local composition, verified PNG, Photoshop script with artwork and three text layers | Inspected the rendered sample, opened it in Preview, checked exported files and script structure | Photoshop installation and execution of the script in a real document |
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

## Reproduction

Run the commands in [the README](../README.md). The speech quality script reports exact matches and returns failure on any mismatch. The application smoke test and unit suite exercise different behavior. Successful unit tests alone do not establish recognition quality or native app compatibility.
