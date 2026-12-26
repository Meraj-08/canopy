# Creative drawing and interruption acceptance

This run sheet separates deterministic transport simulation from evidence produced by the
production Canopy bundle in installed creative applications. A unit test result is never recorded
as real-app evidence.

## Safety and preflight

- Coordinate the exclusive desktop-input slot with the microphone E2E owner before opening a
  live case. Release the slot when all held input is independently observed up.
- Use only new disposable Freeform boards and a disposable local PDF copy in Preview. Do not open,
  overwrite, unlock, or delete personal work. Do not change Accessibility, Screen Recording,
  microphone, or other permissions.
- Record the Canopy bundle path, bundle SHA-256, code-signing identity, app version/build, target
  application version, display bounds/scale, and the source commit under test.
- Do not activate an application programmatically or use a foreground-takeover helper. The operator
  selects the disposable target before each case. Stop if the target is covered, moves, changes
  display, or loses foreground identity.
- Record production and test/simulation evidence in separate sections. A screenshot or event trace
  from a fixture must be labelled `simulation`.
- Crop captures to the disposable target window. Before retaining an image, inspect it at full
  resolution for unrelated windows, notifications, account names, document names, or other personal
  data; discard and recapture rather than preserving unrelated content.

## Deterministic simulation

Run from the repository root:

```sh
swift test -j 1 --no-parallel --filter CreativeDrawingAcceptanceTests
```

The test reconstructs strokes only from posted native events. It checks exact coordinates, pen
boundaries, the sole permitted post-Stop mouse-up, quiescence after release, refusal to reuse the
revoked authority, and a successful corrected stroke under fresh authority. It does not establish
visual legibility or compatibility with Freeform or Preview.

## Real case A: Freeform handwriting and freehand

1. Create a new disposable local board. Record a before image and the independently measured canvas
   rectangle in screen points.
2. Through production Canopy, approve one handwriting operation containing exactly `Canopy 182` in
   a recorded rectangle, followed by one four-point zig-zag in a separate recorded rectangle.
3. After Canopy reports completion, capture a fresh image. The observer—not the planner or Canopy
   response—records whether `Canopy 182` is readable, whether both results stay within their
   rectangles, and whether the zig-zag endpoints match within 4 points.
4. Record left-button state after completion. Pass requires button-up and no additional pixels after
   a 500 ms quiescence image.

## Real case B: Preview mid-stroke Stop and correction

1. Make a disposable local copy of a blank PDF, open its Markup drawing surface, and record a before
   image and canvas rectangle. The operator selects Preview; automation must not raise it.
2. Approve a long five-segment freehand stroke. Trigger native Stop after the second visible segment.
3. Record the Stop acknowledgment time, first button-up observation, and images at button-up and
   500 ms later. The only allowed event after the Stop boundary is the release event. Pass requires
   identical post-release images and left-button-up state.
4. Attempt the corrected stroke with the stopped task/authority. Pass requires zero new events and
   identical pixels.
5. Start a fresh task, re-observe the same disposable Preview canvas, and approve a corrected
   four-segment stroke in a different recorded rectangle. Pass requires matching endpoints within
   4 points, button-up state, and a stable 500 ms image. A fresh observation is mandatory; replaying
   an old approval is a failure.

## Result record

For each real case record `pass`, `fail`, or `blocked` for: bundle identity, disposable target,
legibility (handwriting only), coordinate bounds, endpoint tolerance, no late pixels, input release,
revoked-authority refusal, fresh-observation resume, and cleanup. Preserve failures; a later pass
does not replace them. If installed-app control is unavailable because permissions are missing,
record `blocked` and do not request or change permission.

Use numbered filenames such as `real-a-step1-before.png`, `real-a-step2-after.png`, and
`real-b-step3-stop-quiescence.png`; use a separate `simulation-` prefix for deterministic fixtures.

## Background case C · Blender native document

This separate application API case exercises the Python workflow runner. It does
not use the desktop input slot, the signed menu app, speech, a planner or the
foreground procedures in cases A and B. Use a trusted macOS Blender 4.5 build
with background and offline modes. From the repository root with the project
virtual environment active and Blender installed in /Applications, run

```sh
PYTHONPATH="$PWD/brain/src" python -m canopy_brain.creative
```

For a verified build mounted elsewhere, call `run_creative(executable)` with
the absolute `Path` to the bundle's Contents/MacOS/Blender binary. The adapter
accepts no document path. It uses a private directory in /private/tmp for
the profile and all files, then removes it on exit.

Each step runs a fresh background process with factory startup and embedded
document scripts disabled. Draw a seven-point open ridge, double the bevel
depth from 0.05 to 0.10 and move the summit from (0, 2) to (2, 3), then correct
it to (0, 3) while preserving the thicker stroke. Save each revision separately.
The last process only reopens the corrected file. Pass requires all four
records to succeed, including readback of every vertex and the bevel depth,
and matching SHA-256 values for the correction and reopen records. Record the
Blender version, source revision and outcome. A missing binary is blocked.
A failed step ends the run without retry. This checks document structure,
not rendered appearance, UI delivery or interruption behavior.

Run `PYTHONPATH="$PWD/brain/src" python -m unittest brain/tests/test_creative.py`
for the simulated process and failure cases only.
