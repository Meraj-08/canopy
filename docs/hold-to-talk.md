# Global hold to talk on Mac

Freefall’s README describes holding Control–Space for push-to-talk. Canopy previously handled only shortcut release, which toggled the Assistant. That remains the default, even for long presses.

1. Use Assistant voice input to configure your language and grant microphone access and, for Apple recognition, Speech Recognition access. The shortcut never requests permissions. The existing Apple network transcription choice still applies.
2. In the Canopy menu bar window, open **Shortcut** and enable **Hold to talk and review**. Check the active binding. Control–Space can fall back to Control–Option–Space or Control–Shift–Space when macOS reserves a combination.
3. With the Assistant visible and idle, hold the active shortcut for 350 ms. Wait for **Listening** before speaking. No wake word is required. Tap to toggle the panel as usual, including to reopen it after Hide.
4. Release Space to finish. Review and edit the written draft. If you already typed something, choose **Use transcript** or **Discard transcript**. Sending requires a separate action.

Stop or press Escape in the Assistant to cancel. Hide, switching the shortcut off or disabling hold also cancels pending shortcut audio and transcription. Releasing during preparation cancels. A missing release is checked against the shortcut keys and recording is capped at 30 seconds from key-down. Keep the modifiers held through Space release.

This uses the shared reviewed recorder and HUD. It never enables live voice or screen sharing, types into another app, submits a command or grants approval. Written replies, mode selection, budgets and approval checks remain unchanged.
