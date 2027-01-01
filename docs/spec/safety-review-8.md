# A5 (reach) safety review, canopy-92
Range: a691453..9ac29e2, plus the follow-up source commit a3bda7d and test commit d3d7d91.
Method: read all four source files and four test files. No Swift run by me. The redaction patterns were copied into Python and tried on made-up strings.
Nothing outside the Reach files calls this code, so nothing is exposed today.

VERDICT: safe to keep on the branch. NOT approved for wiring until 1, 2 and 3 are fixed.

## Must fix before wiring
1. Secrets pass the redaction in readArea (ReachText.swift, `cleaned`). These come out unchanged:
   "123456 is your verification code", "Your code is 123456", "PIN: 4821", "CVV 123", "Security code: 991",
   "access_token=...", "client_secret: ..." (underscore defeats \b), "Passcode: <word>", "Passwords\n<value>",
   "Recovery codes\n<codes>". "Password (current)\n<value>" and "Secret\n<line1>\n<line2>" hide the first line only.
   Failure: "read the Inbox area" in Mail sends a login code to an approved online model.
   Fix: do not chase single patterns. If the area's text has a secret word (sensitiveRoleHints plus pin, cvv/cvc,
   security/verification/recovery/backup/login code, passphrase, private key; "_" and "-" count as word breaks), withhold the
   WHOLE area for an online recipient. For a local one, withhold that line and the next lines up to a blank line or 5 lines.
   Any 4-8 digit number in the same or next line as "code" counts too. One test per string above.
   Rows: rowNames uses allowsText, which shares the gap ("PIN 4821" as a note title). Use the same check there.
2. An empty web area counts as a complete scan (ReachAX.read). Missing AXChildren is refused, but an empty list is accepted.
   Browsers and Electron apps can show an empty AXWebArea until their tree is built. A password field there is unseen and the
   result is still .complete. WindowCaptureScope.swift:264 already refuses an empty window or web area; Reach must too.
   Fix in `scan`, not only in ReachAX, so fixtures can test it: AXWindow or AXWebArea with no children = .unfinished.
3. No protected-app check inside Reach. `inspect` and `scan` take any bundle string. Password managers are stopped earlier by
   DesktopTarget, but the system prompts in ActionRisk.protectedBundles (SecurityAgent, LocalAuthentication...) are not in that list.
   Fix: `inspect` returns .blocked when ActionRisk's own protected check says so (make it internal, do not copy the list),
   and takes the bundle from the running process, not from the caller. Test: SecurityAgent, a password manager, empty bundle.

## Should fix
4. readArea does not run scanAndQuarantine on the text; only the area NAME gets it. The integration note leaves it to the caller.
   Do it inside readArea so no caller can forget, and return nil when injection is detected.
5. The area may be the window itself (the splitSecret test reads "Main", the root). That is "read the whole window", not one named
   area. Refuse the root and a top-level AXWebArea for an online recipient.
6. `requiresWebConfirmation` is only a constant on the result. The sticky rule needs native task state and a test that it survives a
   window switch and a replan. Judge at wiring.

## Checked and fine
- Unfinished is never safe: unreadable node, unknown AX error, bad type, shared child, >5000 nodes, depth >128, 1.5 s, Stop and
  cancel all return .unfinished with no data. Results expire 2 s after the scan STARTED.
- A secure field anywhere, even hidden or last of 5000, blocks the whole window. Secure values are never read.
- Editors: AXValue is read only for non-editable static text. Text under an editor is skipped. An editor's own value needs
  requestedField, and only its visible range is read.
- A sensitive word on a control refuses readArea. Secrets are redacted before clipping. Split card and OTP text is caught.
- No logging, printing or saving of text in the sources. The one test print holds a count and a time.
- Online needs an exact match with the approved recipient; default is refuse, for both planner() and readArea.
- Row selection: five bundles, exact surface, no web, no open editor, no layer; twins, several selected rows, and locked or unknown
  notes ask. One write after commitWrite, no retry, two fresh readbacks. a3bda7d matches my earlier conditions.

## Answers to "Questions for canopy-92"
- Bundles: the five are enough with a native signing check. Selecting need not always ask. The AXSelected fallback may add to a
  selection, so allow it only when the previous selection is empty or already this row; otherwise refuse before writing.
- Binding: every later input, as the note now says. An unreadable selection blocks input that acts on a selection.
- Virtualised rows: a twin that AX does not list is unknown, so name the row and its list in any later question that sends or deletes.
  Detached menus: keep the existing focused/menu checks as well; a window scan cannot see them.
- Clipped text is already excluded. Occluded text is still read, which is fine for reading but proves nothing about what the user saw.
- Editable reads: no second question for a local model if the user named the field. For an online model, ask.
- Double-click and calendar: unchanged. No double-click; File > New Event with a question.
