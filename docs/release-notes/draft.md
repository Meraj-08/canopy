# Canopy v0.1.0 (draft)

Canopy brings Pip to your Mac. Type a request or use your voice to get help in the window you choose.

## Three things to try

- **Make room beside your notes.** For **Act**, allow pointer and keyboard control in Canopy and grant Canopy **Accessibility** and **Input Monitoring** in macOS. Bring TextEdit forward and type “Move TextEdit left” in Act. This runs locally without a model or internet connection.
- **Find your way around an app.** Choose **Guide** and ask where to click next. Pip can point to a control or give written directions while you do the clicking and typing.
- **Step away from a progress bar.** Type “Tell me when my download finishes”, choose the window showing progress and click **Start**. Watch looks for signs of completion or failure and gives you a written notice. Check the app before closing it, since Watch can miss a change or misread the result.

## Staying in control

If a window changes after Pip takes a look, a button may have moved. Pip checks the target again and stops if it can’t confirm where to click. An expired approval can’t authorize another click or keystroke.

Click **Stop** to take over. With **Input Monitoring** enabled, you can also press **Esc** twice from any app. Open **History** to see which steps Pip could verify and where it stopped.

## Availability

This first release is still in draft. The planned Mac build targets Apple silicon on macOS 14 or later. There’s no public download yet. Apple Developer ID signing and notarization are still pending.

For now, you can build from source on Apple silicon or Intel. See [Setup](../setup.md) and [Mac packaging](../packaging.md).

Stick to specific requests. Open-ended tasks across multiple apps are outside this release. Live voice recognition and long Watch sessions still need testing on real Macs.
