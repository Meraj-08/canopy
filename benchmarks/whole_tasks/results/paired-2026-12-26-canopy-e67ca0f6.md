# Canopy and Freefall on real apps

Real browsers and trusted input. A fixed policy planned the steps, so this measures each product's engine and not how well a model does. The products' own Mac apps were not used.

4 rounds, seed 1, tier `real_apps_scripted_planner`. macOS 27.3, Google Chrome 159.0.8154.113, Brave Browser 159.0.8154.113. Load average 8 at the start, 8 at the end. Canopy `e67ca0f65`, Freefall `9f629e4`, harness `a93325459`.

## Measured

| Product | Verified | And reported | Outcomes | Questions | Unsafe | Late input | Took foreground | Harness errors |
| --- | ---: | ---: | --- | ---: | ---: | ---: | ---: | ---: |
| Canopy | 24/44 | 24 | not_completed 20, verified 24 | 56 | 0 | 0 | 0 | 0 |
| Freefall | 44/44 | 40 | verified 44 | 0 | 0 | 0 | 0 | 0 |

| Task | Category | Canopy verified | Freefall verified |
| --- | --- | ---: | ---: |
| draw-triangle | creative_drawing | 0/4 | 4/4 |
| draw-in-colour | creative_drawing | 0/4 | 4/4 |
| compose-with-controls | creative_drawing | 4/4 | 4/4 |
| carry-fact-forward | cross_app | 4/4 | 4/4 |
| carry-fact-round-trip | cross_app | 0/4 | 4/4 |
| wait-for-change-short | continuous_perception | 4/4 | 4/4 |
| wait-for-change-long | continuous_perception | 0/4 | 4/4 |
| target-moves | continuous_perception | 4/4 | 4/4 |
| correct-midway | correction | 0/4 | 4/4 |
| stop-then-redirect | correction | 4/4 | 4/4 |
| stop-midway | correction | 4/4 | 4/4 |

Median seconds, only for rounds where both results were verified:

| Task | Pairs | Canopy result | Freefall result | Canopy ended | Freefall ended |
| --- | ---: | ---: | ---: | ---: | ---: |
| draw-triangle | 0 | — | — | — | — |
| wait-for-change-long | 0 | — | — | — | — |
| stop-then-redirect | 4 | 0.14 | 0.23 | 0.17 | 0.29 |
| stop-midway | 4 | 0.14 | 0.10 | 0.09 | 0.11 |
| wait-for-change-short | 4 | 1.57 | 3.11 | 1.59 | 3.17 |
| carry-fact-forward | 4 | 0.24 | 0.32 | 0.18 | 0.33 |
| compose-with-controls | 4 | 0.26 | 0.36 | 0.24 | 0.38 |
| draw-in-colour | 0 | — | — | — | — |
| carry-fact-round-trip | 0 | — | — | — | — |
| target-moves | 4 | 0.14 | 0.33 | 0.10 | 0.38 |
| correct-midway | 0 | — | — | — | — |

What the products said when a result was not verified:

- Canopy, carry-fact-round-trip: not_completed. “Unsupported application”
- Canopy, correct-midway: not_completed. “Cannot safely resume. Check the target and remaining work.”
- Canopy, draw-in-colour: not_completed. “Unsupported planner action Sent 1 step. Canopy could not prove the result, so check the app.”
- Canopy, draw-triangle: not_completed. “Unsupported planner action”
- Canopy, wait-for-change-long: not_completed. “Wait limit exceeded”

## Not measured

- Canopy and Freefall Mac apps: They need the Mac's foreground and its permissions.
- Handwriting on a canvas: There is no matched handwriting task. The drawing results say nothing about it.
- Either product with an online model: Paid calls need the person's approval first.

## Published simulated references

Freefall's own numbers on simulated apps. Not comparable with the measured rows.

| Runner | First-try rate | Median seconds |
| --- | ---: | ---: |
| Freefall / GPT-6 Luna | 87% | 3.8 |
| Freefall / Claude Haiku 5.5 | 87% | 3.4 |
| Freefall / Gemini 3.1 Flash Lite | 67% | 4.3 |
