# Fewer questions: what may run without asking

Reviewer: canopy-92. Design judgement only: nothing built or tested. Rule: undoable steps run; send, delete, pay, passwords or
anything unsure asks. Items marked **(check)** depend on real app behaviour that nobody has confirmed. Until confirmed, they ask.

| Item | Verdict |
|---|---|
| Exact labels and shortcuts in named Apple apps | Yes, with conditions (1) |
| Creating a folder | Yes, with conditions (2) |
| Selecting one row, focusing a text area (C, proposal 1) | Yes, with conditions (3) |
| Replacing text (B) | Yes, with conditions (4) |
| Unsent new Mail draft (B) | Yes, with conditions (5) |
| Save to a new file name | Yes for a never-saved document, with conditions (6). No for Save As on an existing file |
| One approval for a list of steps | Yes, with conditions (7) |
| Proposal 0, read-only check | Yes, with conditions (8) |
| Proposal 3, reading visible text | Yes, with conditions (9) |
| Proposal 4, whole-window scan | Yes, but only if check 0 shows it is needed (10) |
| Proposal 5, double-click | No (11) |

**Estimate for the 20 tasks: 9 questions, one each in F2, T1, T2, N1, N2, R1, R2, C1 and S1.** Without the list approval, about 15.
By hand, if every (check) passes. The measured 36 counts steps judged one by one, so it is not a like-for-like comparison.

## 0. Conditions for everything below
- The native gate is on and the Mac decides. The planner never supplies a reason to run.
- "Named Apple app" means the exact bundle ID **and** Apple's own code signature. A bundle ID alone can be copied.
- The scan is complete, no secure field, no web area above the control, no dialog or sheet unless stated.
- **Private place** means native code can show that nobody else sees it: a local volume, not an iCloud item, not under CloudStorage, not
  a network share. Desktop and Documents may be in iCloud, so test the item, not the path. Unknown means ask.
- "Made by this task" is recorded natively: the exact element that appeared right after Canopy's own input. Never by name.
- Existing repeat, decline, Stop and takeover rules stay. A result that cannot be read back is not verified and ends the run of silent steps.

## 1. Exact labels in named Apple apps: YES, with conditions
- Match app + menu + full label. Anything else asks. Start with this English table and add Hindi only from labels read in the real app.
  - Finder: File > New Finder Window, New Tab, New Folder (see 2); View > as Icons, as List, as Columns, as Gallery
  - TextEdit: File > New; Edit > Find > Find…
  - Notes: File > New Note. Reminders: File > New Reminder. Both make only an empty item; any text in it is judged separately.
  - Mail: File > New Message; File > Save only under 5
  - Preview: View > Thumbnails, Hide Sidebar, Single Page, Two Pages, Continuous Scroll, Zoom In, Zoom Out, Actual Size
  - Safari: Edit > Find > Find…
  - System Settings: the button "About" on the General page. No other button
- **Shortcuts: find the menu item, then press that item instead of sending keys.** A web page cannot catch it and focus cannot move in
  between. This also makes Find in Safari safe. Extend the lookup to Option and to one level of submenu.
- Never on the list: Empty Trash, Move to, New Folder with Selection, Duplicate, Share, Export, Import, Revert, Close, Open Recent.
- Cmd+Down and similar caret keys may run when they only set the caret through Accessibility and read it back.
- *Failure to prevent:* "New Folder with Selection" matched as "New Folder" moves the user's files.

## 2. Creating a folder: YES, with conditions
- Finder, File > New Folder, in a folder that is readable and a private place. In a shared folder others see it, so ask.
- Readback: exactly one new item, with its name editor open. Record it as made by this task.
- Typing its name and pressing Return may run for that item only. The name has no "/", ":" or "." and does not start with a space.
- A name clash or any dialog stops and asks.
- **Renaming an existing item asks once, before typing:** "Rename “plan.txt” to “trip.txt”?" This covers the text and Return.
  Not after typing: clicking elsewhere can commit a half-finished rename that the user meant to decline **(check)**.

## 3. Selecting one row: YES, with conditions
- Only Finder (list view), Notes, Reminders, Preview thumbnails and the System Settings sidebar. Mail and Messages ask: selecting may mark
  as read.
- Set the selection through Accessibility. No click, no key. If it cannot be set **(check)**, ask; do not fall back to a click.
- Readback twice: exactly that one element is selected, with the same name.
- Ask if two rows share the name, several rows were already selected, or the note is locked. Refuse if a name editor is open in the list.
- Do not run the danger-word list on row names. A file called "reset.txt" is only being selected.
- **Selection must bind what follows.** Store the selected elements with every later menu item, shortcut, Return or text step. Recheck
  just before input, void on any difference, and name the row in the question. Include the selection in the repeat identity.
- Row names go to an on-device model, or to an online one only after the user's opt-in.
- *Failure to prevent:* the user approves "Delete" for Trip, the selection moves to Lab, and Lab is deleted.
- Focusing an editable native text field without a name may also run in the named apps. Typing there is judged separately.

## 4. Replacing text: YES, with conditions
- TextEdit only, in a `.txt` file in a private place, or a plain-text document made by this task. Rich text asks: formatting is lost.
- The old text and selection were read in full, at most 2,048 characters replaced, and the result is read back exactly.
- **A working Restore must exist first.** Keep the old text in memory and offer Restore in the receipt. Restore only if the text is still
  exactly what Canopy wrote; otherwise offer to copy the old text. Without Restore this item is a no.
- Ordinary typing into a saved TextEdit file should get the same private-place check. It runs today even if the file is shared.
- Not in Notes, Reminders, Calendar, Pages, web pages or code editors.
- *Failure to prevent:* TextEdit saves by itself **(check)**, so the old text may be gone from disk before anyone looks.

## 5. New Mail draft: YES, with conditions
- The compose window was made by this task with File > New Message. Reply, forward and existing drafts ask.
- To, Cc and Bcc are all readable and empty, checked again right before each step. Hidden or unreadable means ask.
- Subject and body: insert only, never replace, so a signature stays. Codes, secrets and long text still ask.
- The body may be web content **(check)**. Allow it only inside that window in Apple-signed Mail, with exact readback. Otherwise ask.
- File > Save may run for that window. Adding a recipient asks. Send, Send Later and Return in an address field always ask.
- Accepted: the draft may sync to the user's own mail account. If the account is a shared mailbox, others could see it. Say in the
  receipt that a draft was saved.
- *Failure to prevent:* a reply window is taken for a new message and private text sits one click from the wrong person.

## 6. Saving to a new file: YES for a never-saved document
- TextEdit only, document made by this task. The native save panel is the one allowed dialog, and only its Save button.
- Folder: readable, a private place, inside Desktop, Documents or Downloads, no hidden or Library folder.
- Name: ends in `.txt` or `.rtf`, or the panel's visible extension; no "/" or ":", no leading ".".
- Just before pressing, check natively that nothing exists at the final path, **including the extension the app will add**.
- If a Replace question appears, never answer it: stop and ask. Readback: the new file exists and the window now shows that path.
- **Save As on an existing file: NO.** The panel may offer to keep the edits in the original too **(check)**, so one press could change
  two files. Ask.
- **Plain Save over an existing file still asks** (T1, T2). It could run later if Canopy keeps an exact copy it can restore.

## 7. One approval for a list: YES, with conditions
**What it shows:** at most 5 steps, all visible without scrolling: app, window, exact control, full text. Only facts read on the Mac, never
the planner's wording. Mark text that is not in the user's own request as "written by Canopy". For Notes, Reminders and Calendar say
"Others may see this as soon as it is typed." Decline is the default button.

**What it covers:** each step once, in order. The first starts within 30 seconds, all end within 90, and never past the task.

**Before each step** recheck app process, window, document, control, selection and current text against the expected state, and run the
risk rules again. Any difference, any reason that was not shown, an uncertain result, Stop, Esc twice or takeover voids the rest. Then say
exactly which steps were done. Every sent step counts as already approved, so a repeat warns.

**Controls that do not exist yet** are allowed only for these fixed pairs, where the previous step makes exactly one new, empty, focused
field in the same window: New Note → its body; New Reminder → its title; New Event → its title. Without this, N1, R1 and C1 cannot
drop to one question.

**Never in a list; each needs its own question:** send, delete, pay, passwords or codes, permissions, links, checkboxes, pixel clicks,
overwriting or replacing, dialog buttons, repeats, anything in web content. The one exception is the rename in 2.

- *Failure to prevent:* people skim, and harmless steps combine: select another row, then type. So state is checked before every step.

## 8. Proposal 0, read-only check: YES, with conditions
- The user grants the permission and opens the windows. I must read the script before it runs; I have not seen it.
- It may ask whether something could be set, never set or press. Print counts, roles and timings only: no titles, names, text or addresses.
- Use dummy content. Add the **(check)** items above that can be answered without input.

## 9. Proposal 3, reading visible text: YES, with conditions
- On-device model by default. Online only after the user's opt-in, with the recipient shown. Off by default there.
- One named area, about 2 KB, after the whole window passed the secure-field check. Remove secrets. Field values only if the user asked.
- Text is marked untrusted. It never lowers a risk, changes the goal or adds a step to an approval.
- **After any read, typing into web content and following links ask for the rest of the task.** Undoable steps can still leak: a page could
  steer Canopy into typing private text into a search box that sends every letter.
- It removes no questions. It makes S2, F3, M2, Y1 and Y2 possible.

## 10. Proposal 4, whole-window scan: YES, only if needed
- It removes no questions. Build it only if check 0 shows ordinary windows over today's limits.
- It must be at least as strict as now: unfinished, unreadable or over the limit refuses; one secure field anywhere still blocks.
- Count same-name controls over the whole window. Refuse if the pass is over 2 seconds old or the structure changed. Keep today's checks
  just before input. Run old and new side by side on fixtures: the new one may never allow what the old one refused, except for size.

## 11. Proposal 5, double-click: NO
- *Expected failure:* a file that looks like a document opens an app, script or installer. That cannot be undone.
- It saves nothing either, since it would always ask. For C1 use Calendar's File > New Event inside a list approval **(check)**.
- If opening files is needed later: select the row (3), then File > Open, always asking, with name, kind and location.

## Still asking, on purpose
Plain Save over a file (T1, T2), renaming an existing item (F2), any checkbox (R2), page links including `#` links (S1), text in Notes,
Reminders and Calendar (N1, N2, R1, C1: one list question each).

## Build order, one reviewed commit each
1. Section 1 and folders (2). 2. Rows and focus (3) with selection binding. 3. Mail draft (5). 4. Replace with Restore (4), new-file save (6).
5. List approval (7). 6. Reading text (9). None before the one-gate commit is in.

Tests each commit needs: the wanted case runs; and one test per condition showing it asks or refuses when that single fact is missing,
unreadable or changes between the check and the input.
