# Untrusted screen content

Web pages, email, notifications, documents and control names can be written by anyone. Pip reads them
as data. Only the user's request can ask for something.

| Path | Protection |
| --- | --- |
| Planner prompts (`recovery.describe`, `describe_with_delta`) | JSON fields listed in `untrusted_fields`; directives withheld from labels, row context, feedback and unproven steps |
| Rows and visible text (`screen_reading`) | A row or line holding part of a directive is withheld whole. Rows and lines left out of the prompt, or hidden because of a code, are still checked for the gate |
| Window pictures (`capture/vision.py`) | A picture keeps a mark when the text read with it held a directive. The gate stays on while that picture can be sent, even if the page has changed |
| Shared window text (`receive_window_text`) | Text with a directive is dropped whole, and the action gate still turns on |
| Selected rows and items (`receive_selections`) | A selection with a directive is dropped whole and the action gate turns on; one split between a row and a control is withheld from the prompt |
| Result check (`goal_check.verify_goal`) | Receipts are sanitized before review |
| Risk checker (`decider`) | A persuasive label is never sent; the answer is caution |
| Plan tools (`tool_provider_mcp`) and paired agents (`mcp_observation`) | Lines posing as instructions are withheld and a warning is added |
| External handoff (`external_claude`) | Observed text is one sanitized line, so it cannot forge a section |

**The action gate does not depend on the model.** Once a task has seen text posing as instructions, any
step a model proposes that the user did not name needs approval, for the rest of that task. An app the
user did not name is not opened. Without native approval, the step is refused. The gate only adds
approvals: naming Send in a request never removes Send's own approval.

Rules are in `injection_rules.py` and `PromptInjectionFilter.swift`. Change them together and add samples
to `protocol/prompt-injection-v1.json`, which both test suites read. Severity below 7 keeps the text, as
ordinary help pages say it too, but still turns on the gate in the brain.

This covers rows, drawing, visual clicks and window drags too. A step that starts while the user is still
speaking comes only from the user's words, and it never excuses a later step from the gate. It runs as a local
command or not at all: partial speech never starts a planner, routine or online risk check.

## Limits

- Rules match known wording and disguises. A new paraphrase can pass, and then only the standing
  approvals for sending, deleting, paying and access apply.
- Text that exists only in a picture is not scanned. The same standing approvals apply.
- `ToolProviderMCPServer` records `audit.saw_directives`. Whoever connects `on_propose_action` must
  enforce it.
