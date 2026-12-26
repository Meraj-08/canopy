# Installed application validation

Run from the checkout with Python 3.11 or newer. Execution uses the brain's
`httpx` and `websockets` dependencies. Preflight needs only the standard library.

```sh
python -I -B benchmarks/whole_tasks/native_validation.py preflight
python -I -B benchmarks/whole_tasks/native_validation.py run --app chrome --app brave
python -I -B benchmarks/whole_tasks/native_validation.py run
PYTHONPATH=brain/src python -B -m unittest brain/tests/test_native_validation.py
```

The JSON schema is `canopy.native_validation.v1`. Each selected app gets one
row, even if another app fails. Exit 1 means a probe failed, 2 means at least
one blocker remains and no probe failed, and 0 means every selected target was
ready in preflight or passed during execution. Blocked targets stay in the
report. Never count a ready or blocked row as a pass.

Preflight checks a fixed list of system installation locations, including
versioned Photoshop folders. It reads bundle metadata and checks executable
availability for runnable targets. It does not inspect profiles, recent items,
windows, permissions, documents or per-user installation directories. A missing
bundle means only that it was absent from the checked locations. Use trusted
app installations. The bundle ID check does not authenticate code signatures.

## What a pass covers

- **Chrome and Brave** each get a fresh headless profile. DevTools supplies the
  fixed editor at a reserved `.invalid` origin with DNS disabled. The production
  Canopy brain and permit path run with a scripted loopback planner, simulated
  Mac client and simulated approvals. The reader first checks for empty fields,
  no events and an empty origin-private filesystem. The brain requests two edits
  and Save. A separate connection checks both field values and the exact trusted
  input sequence. After closing the editor, a blank tab reopens the sole file
  and compares every UTF-8 byte against the two intended lines, including a
  per-run marker. The report hashes the reopened bytes. A brain outcome of
  `dispatched` remains visible even when independent verification succeeds.
  The temporary profile is removed. No desktop capture, foreground check or
  personal browser profile is involved.
- **Blender** uses the existing [offline ridge workflow](creative-drawing.md#background-case-c--blender-native-document).
  The runner requires one successful attempt at each step and matching hashes
  for the correction and fresh-process reopen.

These are component checks. Keep them separate from signed Canopy.app,
microphone, live model and operator qualification. Neither a browser fixture
nor a saved artifact establishes execution in another application.

## Targets that require separate qualification

| Target | Evidence still needed for a native pass |
| --- | --- |
| Photoshop | Reopen a newly created PSD in an isolated installation. Check editable layers, type and masks against a separate plan. [Poster checks](../../scripts/check-poster.py) also detect damaged exports. JSX alone cannot prove execution. |
| Freeform | Independently measure ink, canvas bounds and release on an isolated disposable board following [case A](creative-drawing.md#real-case-a-freeform-handwriting-and-freehand). |
| Notes | An isolated local store with sync disabled. Read back exactly one new note by identity, folder and both rows. |
| Excel and Numbers | Reopen a new local workbook independently and verify sheet identity, typed cells and a single approved save. The quote workflow fixtures exercise approval gates only. |
| TextEdit and Preview | Verify the actual editor or viewer and document identity. Private draft and PDF file checks cover saved bytes and selectable text only. |
| Pages, Keynote, Safari and Resolve | No isolated execution and readback adapter in this runner. |

The runner never falls back to GUI automation. Do not supply a personal store
or document to unblock any of these cases.
