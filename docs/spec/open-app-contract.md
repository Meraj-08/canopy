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
