# Permission preflight and signed upgrades

Preview shows independent statuses for Accessibility, Screen Recording and
Microphone without asking the OS for access. Refresh after changing permissions.
A missing grant is only a workflow blocker when one of its steps needs it.
Microphone status distinguishes first use, denial, system restrictions and an
unbundled build lacking the required usage description. Speech Recognition
authorization is separate from Microphone; this report does not check it.

Verify the same three read-only checks without opening the workspace:

```sh
./dist/Canopy.app/Contents/MacOS/Canopy --permissions
```

## Manual upgrade acceptance on a dedicated test account

1. Set `CANOPY_CODESIGN_IDENTITY` to an installed Developer ID Application
   identity and run `bash scripts/bundle.sh`. Use the same identity for both
   builds and keep the bundle identifier and install path constant. The default
   ad hoc signing is for local development, not a stable upgrade baseline.
2. Install and launch the first build. Use System Settings or the actual
   recording/capture features to set test grants as desired. Reopen Canopy normally
   if macOS asks, then record the three statuses in Preview. Keep terminal
   diagnostics separate if you use them.
3. Quit Canopy, build a newer revision with the same identity, and verify both
   designated requirements with `codesign -d -r- PATH_TO_APP`. Replace the
   installed copy at the same path, launch it the same way, and check Preview
   again. Record any changed grants and whether the OS or app prompted. Do not
   reset permissions or re-grant them during the comparison.
4. Change one grant in System Settings, restart Canopy if macOS asks, and confirm
   the refreshed status changes for that capability only.

System policy and signing requirements can affect the result. The build script
does not grant permissions, and equivalent signing is not proof of persistence.
Use Preview from the normally launched app as the upgrade acceptance check;
launching the executable directly can have different macOS permission attribution.
