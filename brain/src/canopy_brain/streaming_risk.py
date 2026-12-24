"""Per-plan speculative risk checks. An early result is never authorization."""

from __future__ import annotations

import asyncio
from dataclasses import dataclass

from .commands import Command, CommandKind, CommandParseError, parse_command
from .decider import HIGH_RISK_TEXT_RE, Decision, DecisionEngine, DecisionKind
from .goal_check import normalize_app
from .protocol import AXElement, ExecutionMode, SameLabel
from .safety import RiskAssessment, SafetyDecision, SafetyGate
from .telemetry import now_monotonic_ns


def escalate(fresh: RiskAssessment, early: RiskAssessment | None) -> RiskAssessment:
    """Keep the fresh policy's explanation on ties."""
    if early is None or fresh.decision is SafetyDecision.DENY:
        return fresh
    if early.decision is SafetyDecision.DENY or fresh.decision is SafetyDecision.ALLOW:
        return early if early.decision is not SafetyDecision.ALLOW else fresh
    return fresh


def risk_verdict(decision: Decision) -> RiskAssessment:
    if (not isinstance(decision, Decision) or decision.kind is not DecisionKind.IS_RISKY
            or type(decision.answer) is not bool
            or type(decision.confidence) not in (int, float)
            or not 0 <= decision.confidence <= 1):
        return RiskAssessment(SafetyDecision.DENY, "invalid_risk_decision", tier=2)
    if decision.answer:
        return RiskAssessment(SafetyDecision.CONFIRM, "tier2_risk_escalation", tier=2,
                              risk_score=decision.confidence, countdown_s=15)
    return RiskAssessment(SafetyDecision.ALLOW, "low_risk", tier=2)


@dataclass(frozen=True, slots=True)
class _Control:
    ref: int
    role: str
    label: str
    enabled: bool
    focused: bool
    secure: bool
    ambiguous: bool
    same_label: SameLabel | None = None


@dataclass(frozen=True, slots=True)
class _Snapshot:
    mode: ExecutionMode
    app: str | None
    target: str | None
    consent: bool
    confirmations: bool
    excluded: frozenset[str]
    controls: tuple[_Control, ...]
    general: bool = False

    @classmethod
    def capture(cls, session):
        gate = session.safety
        controls = tuple(
            _Control(ref, el.role, "" if el.secure else el.label, el.enabled,
                     el.focused, el.secure, el.ambiguous, el.same_label)
            for ref, el in session.elements.items()
        )
        return cls(session.mode, session.active_app, gate.target_app, gate.drive_consent,
                   gate.confirmations_enabled, frozenset(gate.excluded_apps), controls, gate.general)


_DENIED = RiskAssessment(SafetyDecision.DENY, "stale_or_invalid_plan")


async def _assess(snapshot: _Snapshot, cmd: Command, decider: DecisionEngine) -> RiskAssessment:
    gate = SafetyGate(confirmations_enabled=snapshot.confirmations, drive_consent=snapshot.consent,
                      target_app=snapshot.target, excluded_apps=set(snapshot.excluded),
                      general=snapshot.general)
    elements = {
        c.ref: AXElement(c.ref, c.role, c.label, (0, 0, 0, 0), c.enabled, c.focused,
                         c.secure, ambiguous=c.ambiguous, same_label=c.same_label)
        for c in snapshot.controls
    }
    result = gate.evaluate(cmd, mode=snapshot.mode, elements=elements, active_app=snapshot.app)
    if result.decision is not SafetyDecision.ALLOW:
        # Gate explanations may contain AX labels. Avoid carrying those into telemetry.
        return RiskAssessment(result.decision, "stream_policy", risk_score=result.risk_score,
                              countdown_s=result.countdown_s)
    if cmd.is_read_only:
        return result
    element = elements.get(cmd.element_ref)
    decision = await decider.decide(DecisionKind.IS_RISKY, {
        "line": cmd.raw, "element_label": element.label if element else "",
    })
    return escalate(result, risk_verdict(decision))


class StreamingRiskPipeline:
    """One serial producer. The context owns all in-flight work for one plan."""

    def __init__(self, session, *, capacity: int = 2):
        if capacity < 1:
            raise ValueError("Expected positive capacity")
        self._session = session
        self._scope = self._identity()
        self._snapshot = _Snapshot.capture(session)
        self._capacity = capacity
        self._local = DecisionEngine(backend="local")
        self._tasks: dict[str, asyncio.Task[RiskAssessment]] = {}
        self._lines: list[str] = []
        self._watcher = None
        self._age_check: asyncio.Task[Decision] | None = None
        self._finished = False
        self._closed = False
        self._invalid = False

    def _identity(self):
        s = self._session
        return (s.observation_id, s.active_app, s.target_app, s.mode, s.scope_id,
                s.safety.target_app, s.safety.drive_consent, s.capture_generation)

    def _current(self):
        s = self._session
        return (not self._invalid and not s.stopped and not s.scope_revoked and not s.capture_held
                and not s.observation_invalidated.is_set() and self._scope == self._identity())

    async def __aenter__(self):
        self._watcher = asyncio.create_task(self._watch())
        return self

    async def __aexit__(self, *exc):
        await self.close()

    def cancel(self) -> None:
        """Revoke this plan immediately, including on provider failure."""
        self._invalid = True
        if self._age_check and not self._age_check.done():
            self._age_check.cancel()
        for task in self._tasks.values():
            if not task.done():
                task.cancel()

    async def _watch(self):
        # Target replacement can advance the revision and clear the event in one tick.
        while self._current():
            try:
                async with asyncio.timeout(0.05):
                    await self._session.observation_invalidated.wait()
            except TimeoutError:
                continue
            break
        self.cancel()

    def _completed(self, task):
        if task.cancelled() or task.exception() is not None:
            self.cancel()

    async def submit(self, cmd: Command) -> None:
        if self._closed or self._finished:
            raise RuntimeError("Plan already closed")
        if (not isinstance(cmd, Command) or not isinstance(cmd.raw, str)
                or len(cmd.raw) > 16384 or len(self._lines) >= 128
                or len(cmd.raw.splitlines()) != 1 or "\x00" in cmd.raw):
            self.cancel()
            raise CommandParseError("Invalid streaming command")
        try:
            parsed = parse_command(cmd.raw)
        except CommandParseError:
            self.cancel()
            raise
        if parsed != cmd:
            self.cancel()
            raise CommandParseError("Inconsistent streaming command")
        self._lines.append(parsed.raw)
        if parsed.raw in self._tasks:
            return
        pending = [task for task in self._tasks.values() if not task.done()]
        if len(pending) >= self._capacity:
            await asyncio.wait(pending, return_when=asyncio.FIRST_COMPLETED)
        if not self._current():
            self.cancel()
            return
        # Only the head can be executed. Speculation must never incur egress or cost.
        blocked_edit = parsed.kind in (CommandKind.TYPE, CommandKind.AX_SET) and not self._session.review_enabled
        # An online checker rechecks the user's choice itself and answers with caution when it is off.
        hidden = self._session.decider_on_this_mac and self._session.hides_from_decider(parsed.element_ref)
        local = blocked_edit or len(self._lines) != 1 or hidden
        decider = self._local if local else self._session.decider
        self._tasks[parsed.raw] = asyncio.create_task(_assess(self._snapshot, parsed, decider))
        self._tasks[parsed.raw].add_done_callback(self._completed)
        # Start the check before a buffered provider delivers another line.
        await asyncio.sleep(0)

    async def wait_for_check(self, index: int = 0) -> RiskAssessment:
        """Wait only for a submitted line, leaving the producer and suffix running."""
        if not self._current() or not 0 <= index < len(self._lines):
            return _DENIED
        task = self._tasks.get(self._lines[index])
        if task is None:
            return _DENIED
        await asyncio.wait([task])
        if task.cancelled() or task.exception() is not None or not self._current():
            self.cancel()
            return _DENIED
        return task.result()

    async def check_plan_age(self, snapshot_ready_ns: int) -> bool:
        """Join the head risk check and optional age veto under the same cancellation scope."""
        decider = self._session.decider
        if (not decider.config.allow_plan_age or not self._current() or self._age_check is not None
                or not self._lines or type(snapshot_ready_ns) is not int or asyncio.current_task().cancelling()):
            return False
        age_ms = (now_monotonic_ns() - snapshot_ready_ns) // 1_000_000
        self._age_check = asyncio.create_task(decider.decide(DecisionKind.IS_PLAN_STALE, {
            "plan_revision": self._scope[0], "current_revision": self._session.observation_id,
            "plan_age_ms": age_ms,
        }))
        await asyncio.wait([self._age_check, self._tasks[self._lines[0]]])
        if not self._current() or self._age_check.cancelled() or self._age_check.exception() is not None:
            return False
        vote = self._age_check.result()
        return (isinstance(vote, Decision) and vote.kind is DecisionKind.IS_PLAN_STALE
                and vote.answer is False and vote.backend == decider.config.backend
                and type(vote.confidence) in (float, int) and 0.8 <= vote.confidence <= 1)

    async def finish(self) -> list[RiskAssessment]:
        if self._closed:
            raise RuntimeError("Plan already closed")
        results = await asyncio.gather(*self._tasks.values(), return_exceptions=True)
        if not self._current() or any(isinstance(r, BaseException) for r in results):
            self.cancel()
            return [_DENIED] * len(self._lines)
        self._finished = True
        return [self._tasks[line].result() for line in self._lines]

    def local_check(self, cmd: Command) -> RiskAssessment:
        """Apply both deterministic tiers to the current observation."""
        s = self._session
        fresh = s.safety.evaluate(cmd, mode=s.mode, elements=s.elements, active_app=s.active_app)
        if not cmd.is_read_only and fresh.decision is SafetyDecision.ALLOW:
            element = s.elements.get(cmd.element_ref)
            label = element.label if element else ""
            if HIGH_RISK_TEXT_RE.search(f"{cmd.raw} {label}"):
                return RiskAssessment(SafetyDecision.CONFIRM, "local_risk", tier=2,
                                      risk_score=0.93, countdown_s=15)
        return fresh

    def final_check(self, cmd: Command, index: int = 0) -> RiskAssessment:
        if (self._closed or not self._current() or asyncio.current_task().cancelling()
                or not 0 <= index < len(self._lines) or self._snapshot != _Snapshot.capture(self._session)):
            return _DENIED
        proposed = parse_command(self._lines[index])
        if proposed != cmd:
            normalize_app(proposed)
            if proposed != cmd:
                return _DENIED
        task = self._tasks.get(cmd.raw)
        if task is None or not task.done() or task.cancelled() or task.exception() is not None:
            return _DENIED
        return escalate(self.local_check(cmd), task.result())

    async def close(self):
        self._closed = True
        self.cancel()
        tasks = list(self._tasks.values())
        if self._age_check:
            tasks.append(self._age_check)
        if self._watcher:
            self._watcher.cancel()
            tasks.append(self._watcher)
        await asyncio.gather(*tasks, return_exceptions=True)
