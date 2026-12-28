"""Single-threaded, synthetic weekly report proposals. No commands or storage.

The fixture author supplies trusted consent and current permission facts. These
objects model lifecycle checks only. A review never authorizes an operation or
asserts that any of the described postconditions have been observed.
"""

from __future__ import annotations

from datetime import date
from enum import StrEnum
from time import monotonic
from typing import NamedTuple


class InvalidProposal(ValueError):
    """Fixed diagnostics only, including for malformed or sensitive fixtures."""


class Action(StrEnum):
    DASHBOARD = "open_dashboard"
    WEEK = "select_week"
    CSV = "download_csv"
    NUMBERS = "open_csv_in_numbers"
    CHART = "create_chart"
    PDF = "export_pdf"


class Chart(StrEnum):
    LINE = "line"
    BAR = "bar"


class Consent:
    """One explicitly authorized synthetic demonstration set."""

    __slots__ = ("_active",)

    def __init__(self, *, authorized: bool):
        self._active = authorized is True

    def revoke(self) -> None:
        self._active = False

    def _check(self) -> None:
        if not self._active:
            raise InvalidProposal("Demonstration consent required")


class Event(NamedTuple):
    consent: Consent
    action: Action
    value: date | Chart | None = None
    sensitive: bool = False

    def __repr__(self):
        return "Event(<redacted>)"


class Step(NamedTuple):
    action: Action
    app: str
    verification: str
    recovery: str


_STEPS = (
    Step(Action.DASHBOARD, "Dashboard", "Weekly report view visible", "Recheck dashboard identity"),
    Step(Action.WEEK, "Dashboard", "Range matches requested Monday through Sunday", "Clarify week"),
    Step(Action.CSV, "Dashboard", "One CSV for selected range", "Reconcile downloads before retry"),
    Step(Action.NUMBERS, "Numbers", "Imported sheet matches CSV", "Confirm source and columns"),
    Step(Action.CHART, "Numbers", "Chart type and report series match", "Review series selection"),
    Step(Action.PDF, "Numbers", "PDF shows requested week and chart", "Check destination for duplicates"),
)


class Slot(NamedTuple):
    name: str
    kind: type


class Review(NamedTuple):
    intent: str
    steps: tuple[Step, ...]
    slots: tuple[Slot, ...]
    fixed_chart: Chart | None


def _review(chart: Chart | None) -> Review:
    slots = (Slot("week_start", date),)
    if chart is None:
        slots += (Slot("chart", Chart),)
    return Review("Weekly report", _STEPS, slots, chart)


def _week(value: object) -> bool:
    return type(value) is date and value.weekday() == 0 and value.toordinal() <= date.max.toordinal() - 6


def _pattern(events: tuple[Event, ...], consent: Consent) -> tuple[date, Chart]:
    if type(events) is not tuple or len(events) != len(_STEPS):
        raise InvalidProposal("Incomplete demonstration")
    for event, step in zip(events, _STEPS):
        if (type(event) is not Event or event.consent is not consent
                or event.sensitive is not False or event.action is not step.action):
            raise InvalidProposal("Unauthorized or unexpected event")
        if step.action is Action.WEEK:
            if not _week(event.value):
                raise InvalidProposal("Expected one complete week")
        elif step.action is Action.CHART:
            if type(event.value) is not Chart:
                raise InvalidProposal("Expected one chart type")
        elif event.value is not None:
            raise InvalidProposal("Unexpected payload")
    return events[1].value, events[4].value


class Permissions:
    """Synthetic permission changes invalidate even previously positive evidence."""

    __slots__ = ("_revision", "_allowed")

    def __init__(self, *, dashboard: bool, numbers: bool, export: bool):
        self.update(dashboard=dashboard, numbers=numbers, export=export)

    def update(self, *, dashboard: bool, numbers: bool, export: bool) -> None:
        self._revision = object()
        self._allowed = dashboard is True and numbers is True and export is True

    def check(self, request: object) -> Evidence:
        return Evidence(request, self, self._revision)


class Evidence(NamedTuple):
    request: object
    source: Permissions
    revision: object


class Proposal:
    """Keep only the abstract pattern. Approval belongs to one review instance."""

    __slots__ = ("_consent", "_review", "_approved", "_pending")

    def __init__(self, demonstrations: tuple[tuple[Event, ...], ...], consent: Consent):
        if type(consent) is not Consent:
            raise InvalidProposal("Missing consent")
        consent._check()
        if type(demonstrations) is not tuple or len(demonstrations) < 2:
            raise InvalidProposal("Repeated demonstrations required")
        samples = [_pattern(events, consent) for events in demonstrations]
        if len({week for week, _ in samples}) != len(samples):
            raise InvalidProposal("Duplicate or conflicting weeks")
        charts = {chart for _, chart in samples}
        self._consent = consent
        self._review = _review(charts.pop() if len(charts) == 1 else None)
        self._approved = False
        self._pending = None

    def __reduce__(self):
        raise TypeError("Proposals are ephemeral")

    @property
    def review(self) -> Review:
        if self._review is None:
            raise InvalidProposal("Deleted proposal")
        self._consent._check()
        return self._review

    def _match(self, review: Review) -> None:
        if self.review is not review:
            raise InvalidProposal("Review is no longer current")

    def edit(self, review: Review, *, chart: Chart) -> Review:
        self._match(review)
        if type(chart) is not Chart:
            raise InvalidProposal("Unknown chart")
        self._approved = False
        self._pending = None
        self._review = _review(chart)
        return self._review

    def approve(self, review: Review) -> None:
        self._match(review)
        self._pending = None
        self._approved = True

    def delete(self) -> None:
        self._review = self._pending = self._consent = None
        self._approved = False

    def begin_validation(self, *, week_start: date, chart: Chart) -> object:
        self._pending = None
        review = self.review
        if not self._approved:
            raise InvalidProposal("Explicit review required")
        if (not _week(week_start) or type(chart) is not Chart
                or (review.fixed_chart is not None and chart is not review.fixed_chart)):
            raise InvalidProposal("Invalid report parameters")
        request = object()
        self._pending = request, monotonic(), week_start, chart
        return request

    def validate(self, request: object, evidence: Evidence, *, week_start: date, chart: Chart) -> Review:
        """Consume one attempt, successful or otherwise, within 30 seconds."""
        pending, self._pending = self._pending, None
        review = self.review
        if not self._approved or pending is None:
            raise InvalidProposal("Fresh validation required")
        token, started, week, style = pending
        if (request is not token or not 0 <= monotonic() - started < 30
                or not _week(week_start) or week_start != week or chart is not style
                or type(evidence) is not Evidence or evidence.request is not token
                or type(evidence.source) is not Permissions
                or evidence.revision is not evidence.source._revision or not evidence.source._allowed):
            raise InvalidProposal("Fresh validation failed")
        return review


def propose(demonstrations: tuple[tuple[Event, ...], ...], consent: Consent) -> Proposal:
    return Proposal(demonstrations, consent)
