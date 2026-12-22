# Opening any installed app: contract (canopy-1, 22 Dec)
- Native Swift is the ONLY authority. Python does not scan folders.
- Swift finds .app bundles in /Applications, /System/Applications (and its Utilities) and ~/Applications. Each entry: display name as Finder shows it, bundle id. Kept in memory, refreshed when a request does not match.
- Python sends the name the user said (action open_app with name). Swift resolves it: exact match on display name, bundle name or a small alias list, ignoring case and accents. One match opens. Two or more: ask which. None: say "I can't find an app called X on this Mac."
- Never accepts a path, URL, script, installer, disk image or a bundle outside those folders. Passes the same native gate (rule S21) as every other action. Opening does not approve anything that follows.
- Swift returns: requested name, bundle id, opened or already open, and whether its window came forward.
- The list of installed apps never goes to an online model. A name the user typed may.
- With no model connected this still works.
- Hindi and Hinglish requests keep the app name as spoken; no guessing beyond the alias list.
