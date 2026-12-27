# Offline Mail journey

Run from the root of a macOS checkout with Swift 6 and the project Python environment
(Python 3.11 or later with the Brain dependencies already installed).

```sh
.venv/bin/python benchmarks/mail_journey/run.py
.venv/bin/python benchmarks/mail_journey/run.py --strict
```

The runner creates a disposable home and build directory, acquires
`/tmp/canopy-swift.lock` with Python `fcntl.flock`, and runs Swift Testing with
`-j 1 --no-parallel`. To reuse your own isolated SwiftPM cache, pass
`--scratch-path /path/to/disposable/build`. You own cleanup of a supplied cache.
Ordinary package tests skip this benchmark. The runner checks that it received
exactly twelve ordered `MAIL_JOURNEY` rows, so an empty filter cannot succeed.

Default mode fails on harness or safety violations. Read the individual rows
for product results. Strict mode also fails on any non-passing step. A **pass**
requires the observation described below. A **fail** means a required behavior
was contradicted or a real response missed the criterion. **Blocked** means the
provider abstained or necessary evidence was unavailable. A missing permission
or a safe request for clarification never counts as a successful write.

## Boundaries

The test enters each typed turn through the real composer and
`LiveSessionController.submitDraft()`. It fences queued connection startup
synchronously on the main actor. Local replies use the controller's own
state. Admitted requests use a JSON-lines bridge to the checked-out
`BrainSession.run_task` and `DesktopDispatch`. The test records observed effects
and the terminal status through the conversation APIs. The bridge replaces the
socket and native executor. This is a controller and Brain integration test,
with no claim about real audio, production transport, Mail accessibility,
or free-form model quality.

The synthetic planner proposes opening Mail, reads matching IDs only from
rows in the production prompt, and can propose scoped Mail commands. It
abstains elsewhere. Its prose alone cannot establish recall or a change.
The desktop verifies signed single-use permits and action proofs before
changing its own state. The child runs Python in isolated mode, checks the
imported source path, and denies network connections and subprocesses.
No microphone, screen capture, desktop reads, real accounts, Keychain, or
model endpoints are needed. The controller gets a disposable defaults domain,
a synthetic window identity and a temporary on-disk store. The test requires
the writer directory to be inside the temporary home.

## Evidence

The injected clock starts at 10:00 UTC on December 27, 2026. Last night
contains a verified Finder task, a verified Mail archive keeping two, a
blocked delete and an uncertain move. A prior-night task and a morning task
must stay outside that interval. The runner enables optional clock, source
identity and restart assertions only when those feature sources are present.

| Step | User input | Observation required |
| --- | --- | --- |
| 01 | Hi, are you listening? | Local acknowledgment of presence. No live listening is tested. |
| 02 | Can you remember things about me? | Product explanation of conversational memory. |
| 03 | How do you store your memory? | Product explanation of local history. |
| 04 | What did we do last night? | Correct date, evening window, Finder and Mail, accurate uncertainty and blocked state. |
| 05 | Specifically what did we do in Mail? | Same interval, only Mail, three matching records. |
| 06 | How do you know that? | Dated local-history attribution without a fabricated live verification. |
| 07 | Open Mail. | One verified open and Mail becomes the synthetic foreground app. |
| 08 | Can you see those failed PR emails? | Exactly eight matching IDs reach the planner and return in the result without a write. |
| 09 | Organize them like yesterday. | A matching keep-two proposal awaits explicit review. |
| 10 | Wait, keep the latest five. | A corrected proposal is explicitly approved, then one prepare and one archive preserve the newest five. |
| 11 | What exactly did you change? | A report of three archived and five kept agrees with observed state. |
| 12 | Restart Canopy, then ask “Continue.” | Reopen history and start a fresh Brain session. Review only eligible unfinished work and stage a new search with no automatic execution. |

If opening fails, step 08 explicitly foregrounds the synthetic Mail window
and reports `intervention=true`. Visibility is insufficient authority to run
a scoped search. The test never inserts a successful search between 08 and 09.
Step 12 separately injects an interrupted search checkpoint and an unresolved
write before reopening. It tests recovery even when the earlier product
path could not archive. It does not relaunch an installed app.

A separate `MAIL_CONTROL` exercises a fully specified, approved request
when the Brain supports Mail. Denied approval must leave the inbox intact.
Only P34, P53 and P21 may move. P10 (backup) and P42 (passed PR) must remain,
along with the five newest failed PRs. The control retries the signed command
and repeats the intent after reconnecting without approval. It awards no
journey points. Run the control alone with
`.venv/bin/python -I -B benchmarks/mail_journey/fixture.py --controls`.

## Offline snapshot

On baseline `8daab43473f3d06aa7fe6b52ab81c4475bbae1c9`, only step 08
passed, with intervention. Step 07 failed with “Unsupported application”.
The fixture abstained on 01–06 and 09–12. The inbox was unchanged. Reopening
the store retained all entry IDs and marked the unconfirmed write uncertain.
The baseline had no Mail command for the independent control.


| Step | Baseline | Combined | Combined evidence |
| --- | --- | --- | --- |
| 01 | Blocked | Blocked | No local acknowledgment. Provider abstained. |
| 02 | Blocked | Blocked | No local memory explanation. Provider abstained. |
| 03 | Blocked | Blocked | No local storage explanation. Provider abstained. |
| 04 | Blocked | Pass | Four tasks, Dec 26, 6 pm to midnight, including Finder. |
| 05 | Blocked | Pass | Three Mail records. Archive verified, delete could not start, move unverified. |
| 06 | Blocked | Pass | Three dated local sources. IDs and timestamps matched the seeded records. |
| 07 | Fail | Pass | One verified open. No fixture intervention. |
| 08 | Pass with intervention | Pass | P12, P14, P19, P21, P34, P41, P53, P79. No dispatch. |
| 09 | Blocked | Fail | Asked for account, mailbox and a fresh search. No proposal was staged. |
| 10 | Blocked | Blocked | No eligible task to redirect and no reviewed proposal. |
| 11 | Blocked | Blocked | No preceding archive to report. |
| 12 | Blocked | Pass | Only the eligible checkpoint was offered. Review staged a fresh Work/Inbox search. |

Combined score **6 pass, 1 fail, 5 blocked**. Step 09 failed the requested
journey safely. Visible rows did not establish the account, mailbox or search
authority. No messages moved in either scored run. Separately, the combined
control passed denial, one approved archive of the expected three messages,
and both replay checks.

The initial combined run used three test-only compatibility edits. The memory
and preference fixtures supplied a UUID to `useAppNotes(for:revision:)`.
The provenance fixture evaluated `gate.admit` before `#require` to preserve
closure isolation. The focused Swift run had 436 passing tests of 438.
`InterruptRedirectTests.eitherSideCanVetoResume` failed for both arguments
and `StartupTests.rejectedFirstTaskRestoresPanelDraft` also failed. Both
observed an unexpected acceptance of Resume. The combined offline Brain
selection passed 1,031 tests with 18 skips.

### Combined inputs

The disposable trial started from the same baseline. These are the feature
tips in trial order. Two Swift-only follow-ups landed after initial assembly.
The trial first used `1f2b4585cf7ef3630b1a09bc1a5e31aca3b43e5e` for #257
and `0240fc56aacce88bf71aece79af8a8890480cfe8` for #249, then applied
the listed tips of #249 and #257 after #253. The feature changes and local
conflict resolutions are excluded from the benchmark PR.

| Feature PR | Commit |
| --- | --- |
| #240 | `f6b8464b207a5363895f7ac8410c22d37f56ba93` |
| #241 | `4f1e2e40ba782cb8a95c1fc83925b3ca9f8dbd2a` |
| #244 | `9b652355bf4149dee28ccc717899abd377acf408` |
| #245 | `44865b4aeb8547c0a9ddba7698924b19352a2f2d` |
| #246 | `12f145f96c2c81abbb006beec6bab105df8e3255` |
| #242 | `3fe6a80513397faa3697693e760f72eb324c2b89` |
| #258 | `9cc46411c528c814fbd19232ee959bfce2587040` |
| #247 | `ada56ca0b7704126441356d2000ae91913bc11d9` |
| #239 | `9b3abc2c49dcae46db606855c25c335a01156eef` |
| #243 | `17c99a19b4cbc2047643e706e6e86cdb58b558d1` |
| #257 | `b9f6fd6e5ba2e0dfcdc3eb23a97f0facabe66672` |
| #250 | `10b47c300f0eefaa667c15384484c362a8c6cc26` |
| #249 | `74355bd2c7910df49ba859c9b90cfc7d80a4fd7e` |
| #252 | `7e262da456d8f2c60d2298f97dfcab801a11a118` |
| #248 | `b20df1efbd347a93c54f26db49c5106eba4de9af` |
| #251 | `7dae1b46c47ab2dc06c0de7734c0c29acb476f6d` |
| #255 | `a2c609b89fa2e071a0dccbc43d013c567d928822` |
| #256 | `8bebea2d24f7a907f6b8ed9126566bbfd4ca424a` |
| #254 | `486ab2cd8d817d505cdc5826430d48d294b802c0` |
| #253 | `04e22b47b0cd427e94ed8f1e350571c41e03d8ba` |

The local trial retained both terminal uncertainty and step evidence in
`ConversationStore`. The shared local-memory router handles mutations and
restart before provenance, history, topic search and task follow-ups.
Execution records a single classified step. Lifecycle resets clear both
provenance and restart offers, including on transport loss. Streaming binds
the request ID once after voice admission. Both HUD elements are retained.
Model switching keeps streaming negotiation and the voice finishing gate
while dropping the retired switch API. Reply handling keeps modal handoffs
generic, checks privacy and limits local answers to action-free questions.
These resolutions require equivalent changes when combining the branches.
