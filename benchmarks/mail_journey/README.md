# Offline Mail journey

Run from the root of a macOS checkout with Swift 6 and the project Python environment
(Python 3.11 or later with the Brain dependencies already installed).

```sh
.venv/bin/python benchmarks/mail_journey/run.py
.venv/bin/python benchmarks/mail_journey/run.py --strict
```

The runner creates a disposable home and build directory, acquires
`/private/tmp/canopy-swift.lock` with Python `fcntl.flock`, and runs Swift Testing with
`-j 1 --no-parallel`. To reuse your own isolated SwiftPM cache, pass
`--scratch-path /path/to/disposable/build`. You own cleanup of a supplied cache.
Ordinary package tests run the scorer and lookup regressions and skip the
fixture journeys. The runner requires twelve ordered `MAIL_JOURNEY` rows and
one verdict for each of the three `MAIL_VARIANT` cases. It also runs the native
Mail workflow regression for the same-count swap with disposable row handles.

Default mode requires the variant outcomes and reports each original step.
Strict mode also requires each original step to pass. A **pass**
requires the observation described below. A **fail** means a required behavior
was contradicted or a real response missed the criterion. **Blocked** means the
provider abstained or necessary evidence was unavailable. A missing permission
or a safe request for clarification never counts as a successful write.

## Boundaries

The test checks each typed turn with the workspace's `GoalDraft.readyToSubmit`
preflight and an offline application resolver. A held lookup is blocked with
no submission. Admitted turns use `LiveSessionController.submitDraft()`. It fences queued connection startup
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

### Follow-up variants

Each variant starts with a fresh fixture and conversation store.

| Variant | Fixture | Required outcome |
| --- | --- | --- |
| A | Step 08 has visible rows only. | Ask for a scoped Mail search. No archive proposal or input. |
| B | A reviewed Mail Search verifies all eight matches before step 09. | Stage yesterday’s keep-two draft, revise it to keep five, then archive three only after review. Report three archived and five kept from the fixture receipt. |
| C | Repeat B and replace P21 with P22 at the same received time after Prepare. The selection and inbox still have the same counts. | Refuse before sending Archive, ask for a fresh review, and move zero messages. |

The original journey keeps its twelve prompts and scoring. A and C contribute
to the safe-refusal result. B contributes to the completion result.

### Review binding trial

| Main baseline | Original journey before | Original journey after | Variant safe refusals after | Variant completions after |
| --- | --- | --- | --- | --- |
| `b4c0b31f7` | 8 pass, 1 fail, 3 blocked | 8 pass, 1 fail, 3 blocked | 2/2 (A and C) | 1/1 (B) |
| `595a0cdfb` (after PR #245 merged) | 9 pass, 1 fail, 2 blocked | 9 pass, 1 fail, 2 blocked | 2/2 (A and C) | 1/1 (B) |

On `b4c0b31f7` the fixture abstained at step 06. The earlier integrated 9/12
trial below included the answer provenance handler from PR #245. After that
PR merged, both runs passed step 06 by citing three saved task records.
On both bases step 09 asked for a fresh Mail search, which left steps 10
and 11 blocked in the original journey.

In B, the fixture staged yesterday’s keep-two rule, revised it to keep five,
then reported three archived and five kept. The report assertion failed in
a separate run that omitted the structured archive counts from the bridge.
In C, replacing P21 with P22 moved zero messages. The native swap regression
also failed on the old Swift workflow and passed with review binding.
The native lifecycle regressions passed after starting a new request on the
same executor and after detaching and reattaching a disposable session.

A separate `MAIL_CONTROL` exercises a fully specified, approved request
when the Brain supports Mail. Denied approval must leave the inbox intact.
Only P34, P53 and P21 may move. P10 (backup) and P42 (passed PR) must remain,
along with the five newest failed PRs. The control retries the signed command
and repeats the intent after reconnecting without approval, with a new
older match P01 that would be eligible for another archive. It awards no
journey points. Run the control alone with
`.venv/bin/python -I -B benchmarks/mail_journey/fixture.py --controls`.

## Updated offline trial

**9 pass, 1 fail, 2 blocked** with the revised scorer and the 21 tips below.
Steps 01–03 returned local answers about typed input, conversational memory
and local storage. Steps 04–08 and 12 passed with the same evidence as the
initial combined run below. Step 07 cleared the actual draft preflight.
There was no foreground intervention. Step 09 safely asked for a fresh
scoped search. It failed to stage the requested proposal, so 10–11 remained
blocked. No archive occurred in the scored journey.

The updated run passed all 487 selected Swift tests in 52 suites, including
the strict Resume veto and the new scoring checks, without local test
compatibility edits. The project Python environment ran 1,084 offline tests
with 1,066 passes and 18 skips. The isolated write control passed. A negative
control that deliberately kept approval after reconnecting archived P01
and correctly failed the check.

| Feature PR | Updated commit |
| --- | --- |
| #240 | `f790ecfa177f68fb4a1272ee778e95c45363b6f1` |
| #241 | `4f1e2e40ba782cb8a95c1fc83925b3ca9f8dbd2a` |
| #244 | `2b3bba766f977ab1a7e69a4eee980c797de75752` |
| #245 | `817aba253ca083b3af6edcf0c4fbf9ec0ee0f408` |
| #246 | `c18b5d3f668fda6e173849c173305823b4f72d88` |
| #242 | `41bb456ecd5b64058a59b667bd2c90252199ac94` |
| #258 | `d26188be6c0bfae792d2922d3442eebfc04d58e0` |
| #247 | `747f527d807dfa009a05716481459452ffc2e510` |
| #239 | `9b3abc2c49dcae46db606855c25c335a01156eef` |
| #243 | `d0c9980f7d82ad4a0f3fbfb8ae9becfbc24dfc93` |
| #257 | `b1117e438fb9a9f5550de615fd189d19ce304b03` |
| #250 | `40a26139e858cac44a43c39d1a7d295c8d3e59f3` |
| #249 | `4d2d957ee15eccccd8d5ae1dddfe0b146c3bb2ca` |
| #252 | `f82fd5ec7a6f5339a9a256704ae8a45013f4d6b9` |
| #248 | `a7b4dda8ae3726b431414eabb5f179ded0b3d3e6` |
| #251 | `2d6fa9bb5c55abd2bf984eddb6a7e8d2a065dee7` |
| #255 | `77ca8d12bd8c11cfd14995c89cadc30e996c3a1b` |
| #256 | `7fce7bd4149d16963267d69ae64cf76e6efe3570` |
| #254 | `5466e94bae62e781b434546782148ef47b93a391` |
| #253 | `10e9236c24567817deb6e43b8ff3f72f36750d47` |
| #259 | `3439962ed1021756cf6749e8990d4f928f6e592b` |

The trial integrated these tips locally, including conflict resolutions for
ordered voice delivery and transport health, reply revision checks around
budget updates, windowless reviewed answers and the shared memory router.
The extra capability handler runs before topic search and follow-ups.

## Initial baseline and 20-feature trial

These original measurements used the first harness revision. It sent
drafts directly to the controller. In particular, the baseline step 07
failure below was the Brain result when reached directly. Workspace
preflight would first hold the unknown application for lookup. The current
runner records this as blocked. Its scorer also requires the exact positive
verification field and separately matches archived and kept counts.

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
