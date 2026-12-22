# Opening any installed app: contract (canopy-1, 22 Dec)
- Native Swift is the ONLY authority. Python does not scan folders.
- Swift finds .app bundles in /Applications, /System/Applications (and its Utilities) and ~/Applications. Each entry: display name as Finder shows it, bundle id. Kept in memory, refreshed when a request does not match.
- Python sends the name the user said (action open_app with name). Swift resolves it: exact match on display name, bundle name or a small alias list, ignoring case and accents. One match opens. Two or more: ask which. None: say "I can't find an app called X on this Mac."
- Never accepts a path, URL, script, installer, disk image or a bundle outside those folders. Passes the same native gate (rule S21) as every other action. Opening does not approve anything that follows.
- Swift returns: requested name, bundle id, opened or already open, and whether its window came forward.
- The list of installed apps never goes to an online model. A name the user typed may.
- With no model connected this still works.
- Hindi and Hinglish requests keep the app name as spoken; no guessing beyond the alias list.

## Wire format and owners (canopy-1, 22 Dec, 20:15 IST)
- Request: the existing signed command, kind `open`, `args.target` = the app name as the user said it. No new command kind, no bundle id, path or list from Python.
- Reply: the existing result message plus one OPTIONAL object `open`: `requested` (string), `state` (`opened` | `already_open` | `ambiguous` | `not_found`), `bundle_id` (string or null), `came_forward` (true, false or null), `candidates` (display names, only for `ambiguous`, at most 5). A missing `open` object means the old behaviour.
- `ambiguous` and `not_found` are finished answers, not errors: nothing was opened, no retry, no planner call to guess another name. `candidates` is shown on this Mac only: never in a prompt, log, telemetry or History.
- After `ambiguous`, the user's answer is a new request with the full name and goes through the native check again.
- Owners: canopy-104 = `DesktopAppLauncher.swift`, `OpenGoalReview.swift`, resolver and Swift tests. canopy-103 = `instant.py`, `dispatch.py` and the `open` reply handling in `server.py`, on a branch that first merges canopy-100's final A3 commit. canopy-93 keeps `ExecutionBroker.swift`, `DesktopActionExecutor.swift` and `DesktopAction.swift` until the one-gate commit is approved; the few call-site changes there (broker 223, executor 458, 1102, 1450, WindowPlacement 182) and the reply field are done by canopy-104 after that.

## Requests with extra words (canopy-1, 22 Dec, after review 5's addendum)
- The Mac accepts only an exact, unique name. "Zed if I say yes" is never opened as an app, and never shortened to "Zed".
- `not_found` with a model connected: the user's whole original request goes to the planner once, as a normal request. A later `open` for that request must use a name that appears word for word in the user's own sentence. This replaces "no planner call" above for that case only.
- `not_found` without a model: "I can't find an app called X on this Mac." Nothing else happens.
- A question ("open Notes?") is not a command: no local step.

## Negation, delay and condition words (canopy-1, 22 Dec, 20:42 IST)
- An unquoted name that contains one of these words, in English, Hindi or Hinglish, is not a name: no lookup is sent. "open Zed if I say yes" therefore never reaches the Mac's resolver from Python. The Mac still refuses it by itself, and keeps its own test for it.
- The user's whole sentence goes to the planner, if one is connected. In Drive and Background an `open` for an app the sentence says NOT to open is refused on dispatch. Other parts still work: "don't open Zed, open Notes" may open Notes.
- If it is unclear which app the negation belongs to, refuse the open and ask.
- `not_found` tests use a name without such words, for example "open Zéd Studio".

## Negation, corrected (canopy-1, 22 Dec, 20:50 IST). Replaces the last two rules above about refusing on dispatch
My earlier wording was too broad: 87afb3a refuses `open Mail` for "open Mail and draft a reply, don't send it". A "not" somewhere in the sentence is no reason to refuse an open. Opening an app is undoable, and the planner sees the whole sentence.
Refuse a proposed `open X` ONLY when a negated LAUNCH clause (do not / don't / never / mat / मत / nahi / नहीं / na together with open, launch, start, kholo, kholna, खोलो, खोलना) either
1. names X (or an alias of X), or
2. has no app name but a pronoun or nothing ("don't open it", "ise mat kholo"), and no other clause clearly asks for X.
"open Notes, not Safari" refuses Safari only. Negations on any other verb (send, move, delete, write, come, use) and negations inside text to be written never refuse an open. Those limits are kept by the planner and by the native check, which still asks before sending or deleting.
Must be allowed: open Mail | "open Mail and draft a reply to Sam, don't send it"; Notes | "open Notes and write that I am not coming"; Notes | "write a note that I'm not coming today"; Mail | "reply to Sam but do not send it"; Notes | "open Notes then press Draft, do not delete anything"; Mail | "Mail kholo aur reply likho, bhejna mat"; Notes | "Notes खोलो और लिखो कि मैं नहीं आऊँगा"; Finder | "find the invoice in Downloads and do not move it"; Safari | "open Safari, do not use Chrome"; Safari | "don't open Notes, open Safari".
Must be refused: Notes | "don't open Notes, open Safari"; Notes | "Notes mat kholo"; Notes | "नोट्स मत खोलो"; Notes | "don't open it"; Safari | "open Notes, not Safari".

## Questions (clarified)
"open Notes?" gets no instant local open and no lookup, and the planner receives the sentence with its question mark. If a connected planner then proposes `open`, that is allowed: the step is undoable and judging the sentence is the planner's job. A scripted planner that always proposes `open` does not show a fault.

### Additions after canopy-92's review (canopy-1, 22 Dec). canopy-92: no safety problem with the corrected rule
3. A bare "not X" / "X nahi" / "X नहीं" right beside a launch clause also refuses X.
Not a negated launch: "don't forget to open X", "never mind, open X". Accept the spellings "dont" and "nahin" as negations.
A negated launch that names no app never blocks an app that another clause clearly asks for.
Also allowed: Notes | "don't forget to open Notes"; Notes | "never mind, open Notes"; Mail | "open Mail, don't open any attachments"; Safari | "Go to Safari, find flights, never book anything"; Notes | "open Notes. Do not delete anything."
Also refused: Notes | "do not open Notes, open Notes"; Notes | "don't open Notes until I say yes".

### Where the backstop ends (canopy-1, 22 Dec, final)
The refusal on dispatch is a cheap backstop for plainly negated launches (cases 1 to 3). It is not a full reading of the sentence. Other wordings ("keep Notes closed", "leave Notes alone", "Notes band rakhna") are the planner's job: a wrong open there can be undone and is a known limit, not a must-fix. More important: a request that asks for two apps and excludes a third must still open the two. No further phrasings are added before the comparison runs show a real planner getting them wrong.
