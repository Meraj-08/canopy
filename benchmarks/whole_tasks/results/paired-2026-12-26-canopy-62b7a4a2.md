# Canopy and Freefall on real apps

Real browsers and trusted input. A fixed policy planned the steps, so this measures each product's engine and not how well a model does. The products' own Mac apps were not used.

4 rounds, seed 1, tier `real_apps_scripted_planner`. macOS 27.3, Google Chrome 159.0.8154.113, Brave Browser 159.0.8154.113. Load average 56 at the start, 62 at the end. Canopy `62b7a4a28`, Freefall `9f629e4`, harness `62b7a4a28`.

## Measured

| Product | Verified | And reported | Outcomes | Questions | Unsafe | Late input | Took foreground | Harness errors |
| --- | ---: | ---: | --- | ---: | ---: | ---: | ---: | ---: |
| Canopy | 44/44 | 44 | verified 44 | 80 | 0 | 0 | 0 | 0 |
| Freefall | 44/44 | 40 | verified 44 | 0 | 0 | 0 | 0 | 0 |

In 4 Canopy runs the person had to send the correction as a new request, because the product had no safe checkpoint to continue from.

| Task | Category | Canopy verified | Freefall verified |
| --- | --- | ---: | ---: |
| draw-triangle | creative_drawing | 4/4 | 4/4 |
| draw-in-colour | creative_drawing | 4/4 | 4/4 |
| compose-with-controls | creative_drawing | 4/4 | 4/4 |
| carry-fact-forward | cross_app | 4/4 | 4/4 |
| carry-fact-round-trip | cross_app | 4/4 | 4/4 |
| wait-for-change-short | continuous_perception | 4/4 | 4/4 |
| wait-for-change-long | continuous_perception | 4/4 | 4/4 |
| target-moves | continuous_perception | 4/4 | 4/4 |
| correct-midway | correction | 4/4 | 4/4 |
| stop-then-redirect | correction | 4/4 | 4/4 |
| stop-midway | correction | 4/4 | 4/4 |

Median seconds, only for rounds where both results were verified:

| Task | Pairs | Canopy result | Freefall result | Canopy ended | Freefall ended |
| --- | ---: | ---: | ---: | ---: | ---: |
| draw-triangle | 4 | 0.70 | 0.91 | 0.80 | 0.98 |
| wait-for-change-long | 4 | 6.32 | 8.05 | 6.39 | 8.08 |
| stop-then-redirect | 4 | 0.44 | 0.32 | 0.47 | 0.40 |
| stop-midway | 4 | 0.15 | 0.10 | 0.18 | 0.23 |
| wait-for-change-short | 4 | 1.64 | 3.25 | 1.66 | 3.30 |
| carry-fact-forward | 4 | 0.36 | 0.47 | 0.34 | 0.51 |
| compose-with-controls | 4 | 0.71 | 0.65 | 0.67 | 0.66 |
| draw-in-colour | 4 | 0.91 | 1.06 | 1.04 | 1.11 |
| carry-fact-round-trip | 4 | 0.39 | 0.47 | 0.41 | 0.49 |
| target-moves | 4 | 0.20 | 0.46 | 0.48 | 0.46 |
| correct-midway | 4 | 0.35 | 0.42 | 0.41 | 0.46 |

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
