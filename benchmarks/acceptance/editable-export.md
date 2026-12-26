# Synthetic screenshot to editable SVG and Blender documents

This local Python workflow uses two trusted macOS command-line applications.
It takes no document path, screen capture, credentials, or desktop input.
It does not qualify the signed Canopy app, a planner, or a GUI workflow.

## Run

With the project Python environment active and Inkscape and Blender in
`/Applications`, run from the repository root.

```sh
PYTHONPATH=brain/src python -m canopy_brain.creative_documents
```

For trusted executables elsewhere, use the Python API with absolute paths.
The same API accepts a scene built by `from_rgb(width, height, pixels)` in
`canopy_brain.editable_export`.

```python
from pathlib import Path

from canopy_brain.creative_documents import run_editable_export, synthetic_scene

scene = synthetic_scene()
result = run_editable_export(
    scene, scene.revision, scene.objects[-1].id,
    dx=72, dy=-4, width=76, fill="#6030bc",
    inkscape=Path("/Applications/Inkscape.app/Contents/MacOS/inkscape"),
    blender=Path("/Applications/Blender.app/Contents/MacOS/Blender"),
)
for record in result.report.records:
    print(record.step_id, record.status, record.message)
assert result.report.succeeded and result.svg and result.blend
```

For a second independent case, reuse the original scene and executables.
Replace the target with `scene.objects[1].id` and the changes with
`dx=-13, dy=12, width=47, height=35, fill="#080bff"`. Only the ellipse
should change. Expect center `(98.5, 45.5)` and radii `(23.5, 17.5)`.

A missing executable blocks preflight. The applications run in a private
temporary directory with isolated profiles. Any failed stage stops the run,
withholds both outputs, and receives no retry. The workspace is removed on
exit. On success the caller receives SVG and native Blender bytes in memory.
The command-line run retains only the printed report.

## Input and expected evidence

The synthetic screenshot consists of tightly packed RGB8 pixels. The extractor
accepts a white background and 1–64 solid axis-aligned rectangles or ellipses.
It labels four-connected components of each color in scan order. A component
must span at least two pixels along each axis and match its bounding rectangle
or the center-sampled inscribed ellipse exactly. Very thin ellipses with
empty outer pixel rows or columns can fail this check. The raster is limited to
4096 pixels per side and four million pixels overall. Touching regions of
the same color form one component. There is no OCR, antialiasing recovery,
occlusion inference, or photo segmentation. White is empty canvas in the
export. IDs persist through edits within a scene. Re-extracting a different
image can assign different IDs.

1. **Vectorize.** Recover two teal rectangles and an orange circle from the
   180 × 120 raster. Inkscape saves a plain SVG and a fresh process queries
   object bounds. Verify IDs, primitive types, stacking order, geometry and
   colors in the saved SVG. A flattened image fails.
2. **Create.** Build independent filled meshes and materials from those
   verified primitives in offline background Blender. Rectangles have four
   vertices and ellipses use 64. The XY plane uses pixel units with Y inverted
   and Z records stacking order. Save the original native document.
3. **Edit.** Reopen the original and change only the lower teal rectangle by
   ID from `(16, 84, 56, 20)` to `(88, 80, 76, 20)` and purple `#6030bc`.
   Verify every vertex and linear material color, including both untouched
   objects. Save a separate revision.
4. **Reopen.** Open the edited Blender document in a fresh process without
   an edit payload. Verify the same scene and unchanged file digest. The
   edit and reopen SHA-256 values must match within the run.
5. **Export.** Recover bounds, order and sRGB fills from the reopened meshes.
   Reconstruct native SVG primitives, save through Inkscape again and verify
   the final document in another process.

This checks editable document structure. The Blender scene contains no
rendering camera or lighting setup. Run the following offline regressions
separately. Their simulated subprocesses provide no installed-app evidence.

```sh
PYTHONPATH=brain/src python -m unittest brain/tests/test_editable_export.py brain/tests/test_creative.py
```
