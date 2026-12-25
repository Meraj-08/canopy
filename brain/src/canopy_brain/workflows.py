"""Declarative workflows and verified window recovery playbooks."""

from __future__ import annotations

import json
import math
import re
import time
import unicodedata
from copy import deepcopy
from dataclasses import dataclass, field
from threading import Lock
from typing import Any, Callable, Protocol
from uuid import UUID, uuid4

from .goal_check import verified_fact_append
from .guardrails import PromptInjectionGuard, normalize_obfuscated_text
from .instant_shortcuts import browser_form_request, browser_request
from .safety import PrivacyShield
from .secret_text import sensitive_lines
from .storage.journal import ActionJournal, JournalStatus, _ACTIONS


@dataclass(frozen=True)
class WorkflowStep:
    step_id: str
    title: str
    action_kind: str
    params: dict[str, Any] = field(default_factory=dict)
    requires_confirm: bool = False
    max_retries: int = 1
    rollback_action: str | None = None
    verify_key: str | None = None
    mandatory_confirm: bool = False  # Explicit approval even with automatic continuation enabled.


@dataclass(frozen=True)
class WorkflowSpec:
    workflow_id: str
    name: str
    description: str
    tags: tuple[str, ...]
    steps: tuple[WorkflowStep, ...]


@dataclass
class StepExecutionRecord:
    step_id: str
    status: str  # "ok" | "dry_run" | "failed" | "rolled_back" | "awaiting_confirm"
    attempts: int
    message: str
    elapsed_ms: float


@dataclass
class WorkflowRunReport:
    workflow_id: str
    dry_run: bool
    succeeded: bool
    records: list[StepExecutionRecord] = field(default_factory=list)
    rolled_back_steps: list[str] = field(default_factory=list)
    rollback_failed_steps: list[str] = field(default_factory=list)


@dataclass(frozen=True)
class _Pending:
    ticket: WorkflowRunReport
    spec: WorkflowSpec
    index: int
    history: list[StepExecutionRecord]
    generation: int | None


ExecutorFn = Callable[[WorkflowStep], tuple[bool, str]]
RollbackFn = Callable[[WorkflowStep], bool]


class WorkflowRunner:
    """Run workflows with single-use confirmation and optional durable effect tracking."""

    def __init__(
        self,
        executor: ExecutorFn,
        rollback: RollbackFn | None = None,
        auto_approve_confirm: bool = False,
        *,
        journal: ActionJournal | None = None,
    ) -> None:
        self._executor = executor
        self._rollback = rollback
        self._auto_approve_confirm = auto_approve_confirm
        self._journal = journal
        # A synchronous executor may call back into this runner, or start a
        # thread and join it. Never block another live operation on that call.
        self._busy = Lock()
        self._pending: _Pending | None = None

    def run(self, spec: WorkflowSpec, dry_run: bool = True) -> WorkflowRunReport:
        report = WorkflowRunReport(workflow_id=spec.workflow_id, dry_run=dry_run, succeeded=True)
        if dry_run:
            return self._execute(spec, report)
        if not self._busy.acquire(blocking=False):
            raise RuntimeError("Workflow already executing")
        try:
            generation = self._journal.generation if self._journal else None
            if self._pending is not None and self._pending.generation != generation:
                self._pending = None
            if self._pending is not None:
                raise RuntimeError("Approve or cancel the pending workflow before starting another")
            return self._execute(deepcopy(spec), report, generation=generation)
        finally:
            self._busy.release()

    def approve_and_resume(self, paused: WorkflowRunReport, step_id: str) -> WorkflowRunReport:
        """Consume this runner's current gate once, before invoking any executor."""
        if not self._busy.acquire(blocking=False):
            raise ValueError("Workflow already executing")
        try:
            gate = self._pending
            if gate is None or gate.ticket is not paused:
                raise ValueError("No matching pending workflow")
            if self._journal and gate.generation != self._journal.generation:
                self._pending = None
                raise ValueError("History grants have been revoked")
            if gate.spec.steps[gate.index].step_id != step_id:
                raise ValueError("Wrong confirmation step")
            self._pending = None
            report = WorkflowRunReport(gate.spec.workflow_id, False, True, records=gate.history)
            return self._execute(gate.spec, report, approved_index=gate.index, generation=gate.generation)
        finally:
            self._busy.release()

    def cancel(self, paused: WorkflowRunReport) -> None:
        if not self._busy.acquire(blocking=False):
            raise ValueError("Workflow already executing")
        try:
            if self._pending is None or self._pending.ticket is not paused:
                raise ValueError("No matching pending workflow")
            self._pending = None
        finally:
            self._busy.release()

    def _execute(self, spec: WorkflowSpec, report: WorkflowRunReport,
                 approved_index: int | None = None, generation: int | None = None) -> WorkflowRunReport:
        start = approved_index if approved_index is not None else 0
        completed_steps = list(spec.steps[:start])
        for index, step in enumerate(spec.steps[start:], start):
            t0 = time.monotonic()
            if report.dry_run:
                report.records.append(
                    StepExecutionRecord(
                        step_id=step.step_id,
                        status="dry_run",
                        attempts=0,
                        message=f"[dry-run] {step.title} ({step.action_kind})",
                        elapsed_ms=(time.monotonic() - t0) * 1000.0,
                    )
                )
                continue

            automatic = self._auto_approve_confirm and (
                self._journal is None or self._journal.automatic_continuation
            )
            if index != approved_index and (step.mandatory_confirm or (step.requires_confirm and not automatic)):
                report.succeeded = False
                report.records.append(
                    StepExecutionRecord(
                        step_id=step.step_id,
                        status="awaiting_confirm",
                        attempts=0,
                        message=f"Paused before confirmation-gated step '{step.title}'",
                        elapsed_ms=(time.monotonic() - t0) * 1000.0,
                    )
                )
                # The public report serves as an identity token only. Callers
                # may mutate it while paused, including nested history records.
                self._pending = _Pending(report, spec, index, deepcopy(report.records[:index]), generation)
                return report

            action_id = None
            if self._journal is not None:
                failure = "History grants revoked."
                try:
                    effect = json.dumps(
                        [step.action_kind, step.params],
                        sort_keys=True, allow_nan=False,
                    )
                    action_id = self._journal.record_intent(
                        session_id=spec.workflow_id, permit_id=step.step_id, command_kind=step.action_kind,
                        target_app=str(step.params.get("app", "")), generation=generation,
                        automatic=step.requires_confirm and index != approved_index, effect=effect,
                    )
                except PermissionError:
                    pass
                except (TypeError, ValueError):
                    failure = "The effect needs review before dispatch."
                if action_id is None or not self._journal.mark(
                    action_id, JournalStatus.DISPATCHED, generation=generation,
                ):
                    report.succeeded = False
                    report.records.append(StepExecutionRecord(step.step_id, "failed", 0, failure, 0))
                    return report

            # A Boolean failure cannot attest that the action was never dispatched.
            try:
                ok, msg = self._executor(deepcopy(step))
                if type(ok) is not bool or not isinstance(msg, str):
                    raise ValueError("Invalid executor reply")
            except Exception:
                ok, msg = False, "Executor failed. Check the outcome before trying again."

            elapsed = (time.monotonic() - t0) * 1000.0
            if action_id is not None and self._journal is not None:
                self._journal.mark(
                    action_id, JournalStatus.VERIFIED if ok else JournalStatus.UNCERTAIN,
                    reason="verified" if ok else "unknown_effect", elapsed_ms=elapsed,
                )
            if ok:
                completed_steps.append(step)
                report.records.append(
                    StepExecutionRecord(
                        step_id=step.step_id,
                        status="ok",
                        attempts=1,
                        message=msg,
                        elapsed_ms=elapsed,
                    )
                )
            else:
                report.succeeded = False
                report.records.append(
                    StepExecutionRecord(
                        step_id=step.step_id,
                        status="failed",
                        attempts=1,
                        message=msg,
                        elapsed_ms=elapsed,
                    )
                )
                # Explicit legacy hooks remain available to unjournaled custom runners.
                if self._journal is None and self._rollback is not None:
                    for prev in reversed(completed_steps):
                        if prev.rollback_action and prev.action_kind not in _ACTIONS:
                            try:
                                restored = self._rollback(deepcopy(prev)) is True
                            except Exception:
                                restored = False
                            if restored:
                                report.rolled_back_steps.append(prev.step_id)
                            else:
                                report.rollback_failed_steps.append(prev.step_id)
                return report

        return report


@dataclass(frozen=True)
class WindowTarget:
    app_id: str
    window_id: str
    instance_id: str  # Native identity for this particular window lifetime.

    @property
    def identity(self) -> tuple[str, str]:
        return self.window_id, self.instance_id


@dataclass(frozen=True)
class WindowState:
    target: WindowTarget
    frame: tuple[float, float, float, float]
    display_id: str

    def __post_init__(self) -> None:
        if (type(self.frame) is not tuple or len(self.frame) != 4 or not all(math.isfinite(v) for v in self.frame)
                or self.frame[2] <= 0 or self.frame[3] <= 0
                or not all((self.target.app_id, self.target.window_id, self.target.instance_id, self.display_id))):
            raise ValueError("Invalid window state")


@dataclass(frozen=True)
class _WindowInverse:
    before: WindowState
    after: WindowState
    generation: int


class RecoveryPlaybooks:
    """Offer one checked geometry inverse per observed placement.

    The trusted adapter supplies window-instance readback and restore. Restore
    must check the expected state and current native authority at dispatch.
    Window geometry lives in memory. Every attempted inverse has a durable receipt.
    """

    def __init__(
        self, journal: ActionJournal, observe: Callable[[WindowTarget], WindowState | None],
        restore: Callable[[WindowState, WindowState], None],
    ) -> None:
        self._journal = journal
        self._observe = observe
        self._restore = restore
        self._inverses: dict[WindowTarget, tuple[str, _WindowInverse]] = {}
        self._lock = Lock()

    def _matches(self, state: WindowState) -> bool:
        try:
            return self._observe(state.target) == state
        except Exception:
            return False

    def remember_placement(self, receipt: str, before: WindowState, after: WindowState) -> bool:
        """Register adapter-verified before and actual after states, including partial placement."""
        if before.target != after.target or before == after or not self._matches(after):
            return False
        generation = self._journal.placement_generation(receipt, after.target.app_id, after.target.identity)
        if generation is None:
            return False
        with self._lock:
            self._inverses[after.target] = (receipt, _WindowInverse(before, after, generation))
        return True

    def undo_available(self, target: WindowTarget) -> bool:
        with self._lock:
            registered = self._inverses.get(target)
        if registered is None:
            return False
        receipt, inverse = registered
        return (self._matches(inverse.after)
                and self._journal.placement_generation(receipt, target.app_id, target.identity) == inverse.generation)

    def recovery_mode(self, command_kind: str, target: WindowTarget) -> str:
        if command_kind in ("move_window", "maximize") and self.undo_available(target):
            return "undo"
        return "manual"

    def undo(self, target: WindowTarget, *, session_id: str, permit_id: str) -> bool:
        """Consume the inverse once and verify restoration with a new readback."""
        with self._lock:
            registered = self._inverses.pop(target, None)
        if registered is None:
            return False
        receipt, inverse = registered
        if (not self._matches(inverse.after)
                or self._journal.placement_generation(receipt, target.app_id, target.identity) != inverse.generation):
            return False
        try:
            action_id = self._journal.record_intent(
                session_id=session_id, permit_id=permit_id, command_kind="window.restore",
                target_app=target.app_id, window=target.identity, effect=f"undo:{receipt}",
                generation=inverse.generation,
            )
        except (PermissionError, ValueError):
            return False
        if not self._journal.mark(action_id, JournalStatus.DISPATCHED, generation=inverse.generation):
            return False
        try:
            self._restore(inverse.after, inverse.before)
        except Exception:
            restored = False
        else:
            restored = self._matches(inverse.before)
        recorded = self._journal.mark(
            action_id, JournalStatus.VERIFIED if restored else JournalStatus.UNCERTAIN,
            reason="verified" if restored else "unknown_effect",
        )
        return restored and recorded


def builtin_workflows() -> dict[str, WorkflowSpec]:
    """Built-in cross-platform Canopy starter workflows."""
    specs = [
        WorkflowSpec(
            workflow_id="focus-mode",
            name="Deep Focus Mode",
            description="Mute notifications, open editor, and enable Privacy Shield.",
            tags=("productivity", "local"),
            steps=(
                WorkflowStep("s1", "Enable Do Not Disturb", "system.dnd", {"enabled": True}),
                WorkflowStep("s2", "Focus Code Editor", "app.switch", {"app": "Visual Studio Code"}),
                WorkflowStep("s3", "Announce Ready", "say", {"text": "Deep focus mode active."}),
            ),
        ),
        WorkflowSpec(
            workflow_id="github-pr-triage",
            name="GitHub PR Triage",
            description="Open open pull requests, summarize diffs, and pause before posting review.",
            tags=("developer", "github"),
            steps=(
                WorkflowStep("s1", "Open GitHub PRs", "app.open", {"url": "https://github.com/pulls"}),
                WorkflowStep("s2", "Highlight Pending Reviews", "draw.box", {"x": 0.1, "y": 0.2, "w": 0.8, "h": 0.5}),
                WorkflowStep("s3", "Submit Review Comment", "ax.invoke", {"target": "Submit review"}, requires_confirm=True),
            ),
        ),
        WorkflowSpec(
            workflow_id="morning-briefing",
            name="Morning Briefing",
            description="Check calendar events, summarize unread priority mail, and show overlay checklist.",
            tags=("daily", "briefing"),
            steps=(
                WorkflowStep("s1", "Open Calendar", "app.open", {"app": "Calendar"}),
                WorkflowStep("s2", "Capture Schedule", "screen.capture", {}),
                WorkflowStep("s3", "Read Briefing Aloud", "say", {"text": "Here is your morning briefing."}),
            ),
        ),
        WorkflowSpec(
            workflow_id="clean-desktop",
            name="Clean Desktop",
            description="Group loose screenshots into a dated folder.",
            tags=("files", "organization"),
            steps=(
                WorkflowStep("s1", "Scan Desktop Files", "fs.list", {"dir": "~/Desktop"}),
                WorkflowStep("s2", "Move Screenshots", "fs.move", {"pattern": "Screenshot*"}),
            ),
        ),
    ]
    for mail in ("Mail", "Gmail"):
        for spreadsheet in ("Excel", "Numbers", "Sheets"):
            specs.append(WorkflowSpec(
                workflow_id=f"{mail.lower()}-quotes-{spreadsheet.lower()}",
                name=f"{mail} quotes to {spreadsheet}",
                description="Read quotes, draft a comparison table, and review before saving.",
                tags=("cross-app", "spreadsheet"),
                steps=(
                    WorkflowStep("quotes", "Read selected quotes", "mail.read_quotes", {"app": mail}),
                    WorkflowStep("table", "Prepare quote table preview", "spreadsheet.preview", {
                        "app": spreadsheet, "source": "quotes",
                        "columns": ("Vendor", "Item", "Quantity", "Unit price", "Currency", "Source"),
                    }),
                    WorkflowStep("save", "Save reviewed spreadsheet", "spreadsheet.save",
                                 {"app": spreadsheet, "source": "table"}, mandatory_confirm=True),
                ),
            ))

    for source in ("Mail", "Gmail", "Notes"):
        steps = (
            WorkflowStep("dates", "Read the selected date reference", "schedule.read_dates", {"app": source}),
            WorkflowStep("availability", "Cross-check the proposed date and time zone", "calendar.check_availability",
                         {"app": "Calendar", "source": "dates"}),
            WorkflowStep("event", "Preview event with the checked date", "calendar.preview_event",
                         {"app": "Calendar", "source": "availability"}),
            WorkflowStep("save", "Save reviewed event without notifying attendees", "calendar.save",
                         {"app": "Calendar", "source": "event", "notify": False}, mandatory_confirm=True),
        )
        if source != "Notes":
            steps += (
                WorkflowStep("reply", "Preview invitation from the saved event", "mail.preview_reply",
                             {"app": source, "source": "save"}),
                WorkflowStep("send", "Send reviewed invitation", "mail.send",
                             {"app": source, "source": "reply"}, mandatory_confirm=True),
            )
        specs.append(WorkflowSpec(
            workflow_id=f"{source.lower()}-calendar-schedule",
            name=f"{source} and Calendar scheduling",
            description="Compare a date reference with Calendar and review the event before saving.",
            tags=("cross-app", "scheduling"),
            steps=steps,
        ))
    return {s.workflow_id: s for s in specs}


@dataclass(frozen=True)
class BrowserField:
    """One visible form field. `value` stays on this Mac and is only for checking a fill."""
    name: str
    kind: str = "text"  # text, checkbox, radio or choice
    group: str = ""
    required: bool = False
    checked: bool = False
    options: tuple[str, ...] = ()
    value: str = field(default="", repr=False)
    locked: bool = False
    secure: bool = False


@dataclass(frozen=True)
class BrowserSnapshot:
    """Local adapter observation. Source and navigation identity come from the browser."""
    source: str
    revision: str
    title: str
    visible_text: str
    facts: tuple[tuple[str, str], ...] = ()
    links: tuple[tuple[str, str], ...] = ()
    query: str = ""
    zoom: int = 100
    complete: bool = True
    human_check: bool = False
    tabs: tuple[tuple[str, str], ...] = ()
    active_tab: str = ""
    scroll_y: int = 0
    headings: tuple[str, ...] = ()
    visible_headings: tuple[str, ...] = ()
    fields: tuple[BrowserField, ...] = ()
    private: bool = False


class LocalBrowserPort(Protocol):
    """Opaque local page IDs only. Adapters must reject external navigation and stale effects."""

    def page(self) -> BrowserSnapshot: ...
    def approve(self, page: BrowserSnapshot, action: str, value: str) -> bool: ...
    def approve_copy(self, page: BrowserSnapshot, destination: str, exact_text: str) -> bool:
        """Show the destination and complete literal text for a single decision."""
        ...
    def perform(self, page: BrowserSnapshot, action: str, value: str) -> None: ...
    def approve_fill(self, page: BrowserSnapshot, target: BrowserField, value: str | bool) -> bool:
        """Show the page, the field and the complete literal value for a single decision."""
        ...
    def fill(self, page: BrowserSnapshot, target: BrowserField, value: str | bool) -> None:
        """Change this one field. Never submit the form."""
        ...
    def original_document(self) -> str: ...
    def read_document(self, identity: str) -> dict[str, Any]: ...
    def append_if_unchanged(self, identity: str, before: str, value: str) -> None: ...
    def stopped(self) -> bool: ...


def _title(text: str) -> str:
    return " ".join(unicodedata.normalize("NFC", text).casefold().split())


_PRIVACY = PrivacyShield()
_GUARD = PromptInjectionGuard()
# Matches the credential names the Mac client leaves to the user.
_CREDENTIAL = re.compile(r"\b(?:pass ?(?:word|code|phrase)|one time|otp|cvv|cvc|csc|2fa|mfa|totp|card number"
                         r"|security code|verification code|api key|secret|token)\b")


def _credential(item: BrowserField) -> bool:
    name = normalize_obfuscated_text(item.name).replace("-", " ").replace("_", " ")
    return item.secure or bool(_CREDENTIAL.search(name))


def _unsafe_label(item: BrowserField) -> bool:
    texts = (item.name, item.group, *item.options)
    return any(_GUARD.scan(text) or _PRIVACY.scrub_label(text)[1] for text in texts)


def _typeable(value: str) -> bool:
    # The joiners are needed for Indic scripts. Other format characters would
    # make the typed value differ from the one shown for approval.
    return len(value) <= 4096 and all(ch.isprintable() or ch in "\u200c\u200d" for ch in value)


def _field_line(item: BrowserField) -> str:
    """Describe a field without its contents. Unsafe page wording is dropped."""
    if _unsafe_label(item):
        return "A field with text I can't safely show"
    if _credential(item):
        return f"{item.name}: yours to fill in"
    state = (("checked" if item.checked else "not checked") if item.kind in ("checkbox", "radio")
             else item.value if item.kind == "choice" and item.value in item.options
             else "filled" if item.value else "empty")
    return f"{item.name}: {state}" + (", required" if item.required else "") + (", locked" if item.locked else "")


class BrowserHandoff(Exception):
    """A written stop. Never continue the remaining steps or replay an uncertain edit."""


class BrowserTaskSession:
    """One active task per session. Only admission creates an ID, never a replan or resume."""

    def __init__(self, port: LocalBrowserPort):
        self._port = port
        self._active: tuple[UUID, BrowserWorkflow] | None = None
        self._lock = Lock()

    def start(self) -> UUID:
        with self._lock:
            if self._active is not None:
                raise BrowserHandoff("Finish the current task first.")
            task_id = uuid4()
            self._active = task_id, BrowserWorkflow(self._port)
            return task_id

    def resume(self, task_id: UUID) -> BrowserWorkflow:
        with self._lock:
            if self._active is None or self._active[0] != task_id:
                raise BrowserHandoff("This task is no longer active.")
            return self._active[1]

    def end(self, task_id: UUID) -> None:
        with self._lock:
            if self._active is None or self._active[0] != task_id:
                raise BrowserHandoff("This task is no longer active.")
            self._active[1].close()
            self._active = None


def _visible_fact(value: str, page: BrowserSnapshot) -> bool:
    # Format controls include zero-width joiners, bidi overrides and Unicode tags.
    # Also exclude invisible marks and variation selectors outside that category.
    return (value in page.visible_text and value.isprintable()
            and not re.search(r"[\u034f\u115f\u1160\u17b4\u17b5\u180b-\u180f\u3164"
                              r"\ufe00-\ufe0f\uffa0\U000e0100-\U000e01ef]", value))


class BrowserWorkflow:
    """One original document and at most one edit per local task, across all replans."""

    def __init__(self, port: LocalBrowserPort):
        self.port = port
        self._original = port.original_document()
        self._history: dict[str, list[tuple[str, str, str]]] = {}
        self._closed = False
        self._busy = Lock()

    @property
    def original_document(self) -> str:
        """The destination document bound when this workflow started."""
        return self._original

    def close(self) -> None:
        self._closed = True
        self._history.clear()

    def _page(self) -> BrowserSnapshot:
        from .recovery import CHALLENGE

        if self._closed or self.port.stopped():
            raise BrowserHandoff("Stopped.")
        page = self.port.page()
        if page.private:
            raise BrowserHandoff("I don't read or fill private windows.")
        text = "\n".join([page.title, page.visible_text, *(s for pair in page.facts for s in pair),
                          *(title for title, _ in page.links)])
        if page.human_check or CHALLENGE.search(" ".join(text.split())):
            raise BrowserHandoff("This page wants to know you're human. That part is yours.")
        if self._closed or self.port.stopped():
            raise BrowserHandoff("Stopped.")
        if (not page.complete or not re.fullmatch(r"[A-Za-z0-9_-]{1,80}", page.source)
                or not page.revision or sensitive_lines(text.splitlines())):
            raise BrowserHandoff("I couldn't safely read this page.")
        return page

    def step(self, request: str) -> str:
        """Accept only an original user clause. Never feed observations back as requests."""
        if not self._busy.acquire(blocking=False):
            raise BrowserHandoff("A step is still running.")
        try:
            if self._closed or self.port.stopped():
                raise BrowserHandoff("Stopped.")
            if form := browser_form_request(request):
                if sensitive_lines([request]) or _PRIVACY.scrub_request(request)[1]:
                    raise BrowserHandoff("Please enter passwords, codes and card details yourself.")
                return self._form(*form)
            command = browser_request(request)
            if command and not sensitive_lines([request]):
                return self._run(*command)
            raise BrowserHandoff("Please name one page, result or fact.")
        except BaseException as error:
            self.close()
            if isinstance(error, BrowserHandoff) or not isinstance(error, Exception):
                raise
            raise BrowserHandoff("I couldn't check the result. Please check before repeating.") from error
        finally:
            self._busy.release()

    def _run(self, action: str, value: str) -> str:
        page = self._page()
        if action in ("copy", "weather", "traffic"):
            name = value or action
            matches = [v for k, v in page.facts if _title(k) == _title(name)]
            if (len(matches) != 1 or not matches[0].strip() or len(matches[0]) > 512
                    or not _visible_fact(matches[0], page)):
                raise BrowserHandoff("I couldn't find one exact fact.")
            fact = matches[0]
            if action != "copy":
                return f"{action.capitalize()} from {page.source} — {fact}"
            return self._copy(page, fact)

        requested = value
        if action == "follow":
            links = [target for title, target in page.links if _title(title) == _title(value)]
            if len(links) != 1:
                raise BrowserHandoff("I couldn't find one exact result.")
            value = links[0]
        elif action == "scroll":
            targets = [h for h in page.headings if _title(h) == _title(value)]
            if len(targets) != 1:
                raise BrowserHandoff("I couldn't find one exact section to scroll to.")
            value = targets[0]
        elif action in ("next_tab", "previous_tab"):
            if len(page.tabs) < 2:
                raise BrowserHandoff("There is no other tab to switch to.")
            indices = [i for i, (_, tid) in enumerate(page.tabs) if tid == page.active_tab]
            if len(indices) != 1:
                raise BrowserHandoff("I couldn't tell which tab is active.")
            step = 1 if action == "next_tab" else -1
            next_idx = indices[0] + step
            if not 0 <= next_idx < len(page.tabs):
                raise BrowserHandoff("There is no tab in that direction.")
            value = page.tabs[next_idx][1]
            action = "switch_tab"
        elif action == "switch_tab":
            if len(page.tabs) < 2:
                raise BrowserHandoff("There is no other tab to switch to.")
            matches = [tid for title, tid in page.tabs if _title(title) == _title(value)]
            if len(matches) != 1:
                raise BrowserHandoff("I couldn't find one exact tab.")
            value = matches[0]
        if action in ("open", "follow") and not re.fullmatch(r"[A-Za-z0-9_-]{1,80}", value):
            raise BrowserHandoff("I couldn't verify a local destination.")
        if action == "switch_tab" and not re.fullmatch(r"[A-Za-z0-9_-]{1,80}", value):
            raise BrowserHandoff("I couldn't verify that tab.")
        tab_history = self._history.get(page.active_tab, [])
        if action == "back" and not tab_history:
            raise BrowserHandoff("There is no previous page in this task.")
        if action in ("search", "follow") and self.port.approve(page, action, value) is not True:
            raise BrowserHandoff("Stopped before changing the page.")
        if self._page() != page or self.port.stopped():
            raise BrowserHandoff("The page changed. Please check it again.")
        self.port.perform(page, action, value)
        after = self._page()
        if action in ("zoom", "zoom_out", "search", "scroll") and after.source != page.source:
            raise BrowserHandoff("The page address changed unexpectedly. Please check it.")
        if action == "back":
            expected = self._history.get(page.active_tab, []).pop()
            verified = after.active_tab == page.active_tab and (after.source, after.query, after.title) == expected
        elif action == "zoom":
            verified = after.source == page.source and after.query == page.query and after.zoom > page.zoom
        elif action == "zoom_out":
            verified = after.source == page.source and after.query == page.query and after.zoom < page.zoom
        elif action == "search":
            verified = after.source == page.source and after.query == value
        elif action == "scroll":
            # Verify the exact heading is in the viewport after scrolling (or already in view).
            verified = (
                after.source == page.source
                and after.query == page.query
                and any(_title(h) == _title(value) for h in after.visible_headings)
            )
        elif action == "switch_tab":
            verified = after.active_tab == value
        else:
            verified = after.source == value and (action != "follow" or _title(after.title) == _title(requested))
        if not verified or (action != "scroll" and after.revision == page.revision):
            raise BrowserHandoff("I couldn't verify the page change.")
        if action in ("open", "follow", "search"):
            self._history.setdefault(page.active_tab, []).append((page.source, page.query, page.title))
        return f"Checked {after.source} at {after.zoom}%."

    def _form(self, action: str, name: str, value: str) -> str:
        page = self._page()
        if action == "read_form":
            if not page.fields:
                raise BrowserHandoff("I couldn't find a form on this page.")
            return "\n".join(_field_line(item) for item in page.fields)
        if any(_credential(item) for item in page.fields):
            raise BrowserHandoff("This page asks for a password or code. That part is yours.")
        matches = [item for item in page.fields if _title(item.name) == _title(name)]
        if len(matches) != 1:
            raise BrowserHandoff("I couldn't find one exact field.")
        target = matches[0]
        if target.locked or _unsafe_label(target):
            raise BrowserHandoff("I can't safely fill that field.")
        wanted: str | bool = value
        if action == "fill" and target.kind == "text":
            if not _typeable(value):
                raise BrowserHandoff("That value has characters I can't show you.")
        elif action == "choose" and target.kind == "choice":
            options = [option for option in target.options if _title(option) == _title(value)]
            if len(options) != 1:
                raise BrowserHandoff("I couldn't find one exact option.")
            wanted = options[0]
        elif action == "check" and target.kind in ("checkbox", "radio"):
            wanted = True
        elif action == "uncheck" and target.kind == "checkbox":
            wanted = False
        else:
            raise BrowserHandoff("That doesn't fit this kind of field.")
        if self.port.approve_fill(page, target, wanted) is not True:
            raise BrowserHandoff("Stopped before filling the form.")
        if self._page() != page or self.port.stopped():
            raise BrowserHandoff("The page changed. Please check it again.")
        self.port.fill(page, target, wanted)
        after = self._page()
        if after.source != page.source:
            raise BrowserHandoff("The page address changed unexpectedly. Please check it.")
        now = [item for item in after.fields if (item.name, item.group, item.kind) == (target.name, target.group, target.kind)]
        state = now[0].checked if len(now) == 1 and isinstance(wanted, bool) else now[0].value if len(now) == 1 else None
        if state != wanted or after.revision == page.revision:
            raise BrowserHandoff("I couldn't verify that field. Check the form before repeating.")
        return f"Checked {target.name} on {after.source}. The form is not submitted."

    def _copy(self, page: BrowserSnapshot, fact: str) -> str:
        identity = self._original
        if not identity:
            raise BrowserHandoff("I couldn't identify the original document.")
        initial = self.port.read_document(identity)
        before = initial.get("content")
        if (initial.get("destination_id") != identity or initial.get("source") != "textedit_document_readback"
                or initial.get("readback_available") is False or not isinstance(before, str)
                or fact in before or sensitive_lines(before.splitlines()) or self._page() != page or self.port.stopped()):
            raise BrowserHandoff("Please check the original document before writing.")
        if self.port.approve_copy(page, identity, fact) is not True:
            raise BrowserHandoff("Stopped before writing to the document.")
        if self._page() != page or self.port.stopped():
            raise BrowserHandoff("The page changed. Please check it again.")
        # Consume the edit before crossing the dispatch boundary, even if its reply is lost.
        self._closed = True
        self.port.append_if_unchanged(identity, before, fact)
        observed = self.port.read_document(identity)
        if not verified_fact_append(identity, before, fact, observed):
            raise BrowserHandoff("I couldn't verify the edit. Check the original document before repeating.")
        return f"Checked the original document against {page.source}."
