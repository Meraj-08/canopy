# Photoshop lesson on authenticated loopback

Negotiate `task.started`, `voice.observe` and `lesson.v1`. The client must
also negotiate the normal verified voice route before continuous recording.
The dedicated lesson bypasses planning. The user can type or say
“Pip, teach me how to remove the background in Photoshop.” Speech must
pass the normal final transcript, confidence and noise checks.

1. Brain emits `task.started` with `lesson_id` (UUID), `target_app`,
   `mode`, `origin` (typed, voice, check or resume) and `handoff`. Each
   `ax.query` carries a new `request_id`, `purpose: lesson`, `origin`,
   `handoff` and `revalidate`.
2. Reply with a matching fresh `ax.result`. Require a complete scan of
   `com.adobe.Photoshop`, a stable UUID `scope_id`, positive `window_id`,
   increasing `capture_generation`, and opaque `lesson_document_id` derived
   locally from the document identity. Never send the document path.
3. `task.updated.task` includes `lesson_id`, `step`, `status`, `summary`,
   and the observed `ref` while waiting. After a user click, send
   `lesson.check` with the same `lesson_id` for another turn. A click
   alone cannot advance the lesson. Each change must reveal the next
   unique enabled AXButton in order, Properties → Quick Actions →
   Remove Background. A lesson may begin at an already visible button.
4. Only the transition from Remove Background to a newly visible unique
   AXStaticText “Background Removed” with native `lesson_status_verified`
   set to true and the old button absent can complete the lesson. The
   native verifier must distinguish a Photoshop status from document
   content. A mask alone is insufficient. This contract does not establish
   that a given Photoshop release exposes this evidence.

## Taking over

“Actually, you do it.” requests the current step. The HUD button sends
`lesson.handoff` with only the active `lesson_id`. A Guide or dry-run
session can return `switch_required` only after checking the same control
again. The Mac requires existing Drive consent, confirmations and an
explicit switch approval. It stops live sharing and opens a new Drive
connection with a new grant. An empty `lesson.resume` requests a new
observation. The Mac compares the document, window, step and control
geometry before sending `lesson.handoff` for the new ID. No review,
reference or permit survives the switch.

For each remaining step, obtain a fresh matching observation. Brain sends
`lesson.approval` with the exact proposed command, label, scope, window,
document, lesson and one-use review ID. The Mac shows the document, action
and expected effect. Reply with `confirm.reply` containing only `review_id`
and boolean `approved`. Approval expires after 30 seconds. A second query
with `revalidate: true` must prove the unchanged control and document at a
new generation before Brain signs `action.execute`. The native executor
must still check the exact approved command and target before pressing.

Send a fresh `ax.elements` with the same evidence fields and `cmd_id`, then
a verified `action.result` for that command. Only a verified transition
permits the next offer. No attempted step is dispatched twice. Stop or
disconnect cancels the pending work. An uncertain effect needs inspection.

## Adaptive lessons

The same local protocol accepts a constrained request such as “Pip, teach me
how to show the sidebar and toolbar in Finder” or “Show me how to hide the
ruler in TextEdit.” An omitted app uses the bound or observed app. The client
and Brain both check the bundle, workflow, window, opaque surface identity
and fresh control evidence. These lessons bypass the planner. The two-control workspace
lesson stays manual. A single Show or Hide step can be handed over only
in an existing Drive session bound to that app. This requires the same
review, fresh revalidation and one-use signed action as Photoshop. The
Mac must verify native toolbar ancestry before pressing and check the
inverse control afterwards. Brain requires a new correlated observation,
the old label absent, a unique inverse and a verified observed effect.
An ambiguous receipt cannot authorize another press.

| Bundle | Supported Show and Hide controls |
| --- | --- |
| com.apple.finder | Sidebar, Toolbar, Preview |
| com.apple.Preview | Sidebar, Toolbar, Inspector |
| com.apple.Safari | Sidebar, Toolbar |
| com.apple.TextEdit | Ruler, Toolbar |

The workflow field on the start and task update is `photoshop`,
`show_workspace` for both sidebar and toolbar, or a pair such as
`hide_ruler`. Adaptive steps use `adaptive` until `completed`. Each feature
requires exactly one visible, enabled AXButton with its exact English
Show or Hide label. App versions and layouts without these controls cannot
be verified. For the workspace lesson either control may be used first.
Brain recomputes the remaining controls on every check. Completion requires
an earlier incomplete sample and every inverse button visible together.

“Pause lesson” returns a paused update without a reference or observation
request. “Resume lesson” starts a fresh turn with the same ID and origin
`resume`. A completed-looking resume sample cannot prove a transition.
Stop the current lesson before choosing another workflow.

## Checking a saved Canopy poster offline

The poster exporter creates a project folder with PNG artwork and
`Create Poster.jsx`. The editable text is stored as Photoshop instructions.
A flattened PNG alone cannot establish the layer order or editable type.

Before exporting, save the intended layout as a separate JSON file. Keep it
outside the project folder. The plan has two arrays in drawing order.

| Array | Fields for each entry |
| --- | --- |
| `rasters` | `name` without the extension and `sha256` of the intended PNG bytes, in lowercase hexadecimal |
| `captions` | `text`, PostScript font name in `font`, `baseline` in pixels from the top, `size` in points and integer `tracking` in thousandths of an em |

Start with Artwork, followed by Subject and Lighting when used. Include the
top line, one or two title lines and the bottom line. Use the actual fitted
size and capitalized title. Derive the plan from the intended artwork and
layout before saving. Copying values from the reopened files would hide
export mistakes.

Run the checker with Python 3.11 or newer.

```sh
python3 scripts/check-poster.py "$PROJECT_FOLDER" "$PLAN_JSON"
```

The checker reads the saved project without executing scripts or opening an
app. It checks the 1200 × 1800 PNGs against the original artwork, the 72 dpi
canvas, placement order, centered editable type, font requests, tracking and
baseline positions. A mismatch exits with a nonzero status. The generated
round trip in `PosterTests.reopenGeneratedPosterAgainstSavedPlan` shows how to
save a plan and checks that altered or missing layers fail.

For a live check, use a new disposable document with the user's agreement.
Open the trusted export in Photoshop. Inspect the placed artwork and type
layers, look for font substitution or clipping, and compare the line spacing
with the plan. Save a new layered PSD, export a separate PNG, close and
reopen both, and confirm the PSD still has editable type and the PNG matches
the intended composition and dimensions.

The checker can then read those saved files without opening an app. Export the
intended picture from Canopy as the reference.

```sh
python3 scripts/check-poster.py "$PROJECT_FOLDER" "$PLAN_JSON" \
  --psd saved.psd --png exported.png --reference intended.png
```

It checks the PSD's size, resolution, layer count and order, that no layer is
hidden, faded, clipped, merged or grouped, and that every caption is still live
type with the planned text, font, size, tracking, centered alignment and
baseline. A font Photoshop replaced fails here. The PNG is compared with the
reference in 40-pixel squares, so antialiasing may differ but a missing or moved
line fails. It reads 8-bit RGB PSD files only and does not compare the pixels
inside each PSD layer. The automated tests use synthetic files built from
Adobe's published format. No PSD saved by Photoshop has been checked yet, so an
unexpected layout there may need a change to the reader.
