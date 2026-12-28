"""Scoped, opt-in loopback planning. Only the HTTP connection persists.

The owner negotiates planning and supplies fresh, authorized observations. Replies
are untrusted planner lines for the ordinary parser, risk and verification path.
"""
from __future__ import annotations

import asyncio
from collections.abc import AsyncGenerator, Callable
from contextlib import aclosing
from copy import copy

import httpx

from .. import connections
from ..egress.policy import EgressViolation, LOCAL_VENDORS, LOOPBACK_HOSTS
from ..providers import ModelRouter, OpenAICompatibleAdapter
from .live_contract import LiveScope
from .local import _WarmLocalAdapter


class _PlannerAdapter(_WarmLocalAdapter):
    def _decode(self, chunk: dict) -> tuple[str, bool]:
        if "model" in chunk and chunk["model"] != self.spec.model:
            raise EgressViolation("Local planner reported a different model")
        return super()._decode(chunk)


class LocalPlanner:
    """One task's local connection pool, separate from chat and verification."""

    def __init__(self, router: ModelRouter) -> None:
        self._router = router
        self._specs = tuple(router.specs)
        self._configured = tuple(router.adapters)
        if not self._specs or len(self._specs) != len(self._configured):
            raise EgressViolation("Missing local planner route")
        for spec, adapter in zip(self._specs, self._configured):
            if (spec.vendor not in LOCAL_VENDORS or spec.key_env is not None or spec.compatible is not None
                    or not connections._model_id(spec.model) or "cloud" in spec.model.lower()
                    or type(adapter) is not OpenAICompatibleAdapter or adapter.spec != spec):
                raise EgressViolation("Expected a configured local planner")
            try:
                url = httpx.URL(adapter.endpoint_url())
            except httpx.InvalidURL:
                raise EgressViolation("Invalid local planner endpoint") from None
            if (url.scheme not in {"http", "https"} or url.host not in LOOPBACK_HOSTS
                    or url.userinfo or url.query or url.fragment):
                raise EgressViolation("Expected a loopback planner endpoint")
            router.egress.validate_url(str(url), vendor=spec.vendor)
        self._scope: LiveScope | None = None
        self._adapters: list[_PlannerAdapter] = []
        self._reading: asyncio.Task | None = None

    def close(self) -> list[asyncio.Task]:
        """Invalidate even a prepared or buffered reply before scheduling cleanup."""
        self._scope = None
        old, self._adapters = self._adapters, []
        reading, self._reading = self._reading, None
        if reading and reading is not asyncio.current_task():
            reading.cancel()
        return [job for adapter in old if (job := adapter.close_connection())]

    def _bind(self, scope: LiveScope) -> None:
        if (not scope.complete or scope.provider != self._specs[0].full_name
                or any(type(s) is not str or not s.strip() for s in (scope.app_id, scope.task_id, scope.scope_id))
                or any(type(n) is not int or n <= 0 for n in (scope.window_id, scope.display_id))):
            self.close()
            raise EgressViolation("Incomplete local planning scope")
        if self._scope == scope:
            return
        self.close()
        self._adapters = [
            _PlannerAdapter(spec, egress=self._router.egress, transport=original.transport)
            for spec, original in zip(self._specs, self._configured)
        ]
        self._scope = scope

    async def prepare_plan_lines(
        self, *, system: str, prompt: str, frame_jpeg: bytes | None, scope: LiveScope,
        still_current: Callable[[], bool], on_submit: Callable[[str], None], timeout_s: float = 45.0,
    ) -> AsyncGenerator[tuple[str, str, float], None]:
        owner = self._router
        self._bind(scope)
        adapters = self._adapters

        def check() -> None:
            if (self._adapters is not adapters or not still_current()
                    or tuple(owner.specs) != self._specs or tuple(owner.adapters) != self._configured
                    or tuple(a.spec for a in owner.adapters) != self._specs
                    or any(a.egress is not owner.egress or a.transport is not original.transport
                           for a, original in zip(adapters, owner.adapters))):
                if self._adapters is adapters:
                    self.close()
                raise EgressViolation("Local planning scope changed")

        check()
        # As in ModelRouter.for_conversation, keep the concrete AppNotesRouter,
        # task context and budget. Planning also shares the original circuits,
        # audit hooks and timing, without swapping adapters on concurrent readers.
        turn = copy(owner)
        turn.adapters = adapters
        owner.last_timing = None

        def submit(name: str) -> None:
            check()
            owner.last_timing = turn.last_timing
            on_submit(name)
            check()

        source = await turn.prepare_plan_lines(
            system=system, prompt=prompt, frame_jpeg=frame_jpeg, on_submit=submit,
            check_current=check, timeout_s=timeout_s,
        )
        check()

        async def lines():
            async with aclosing(source):
                while True:
                    check()
                    if self._reading:
                        raise RuntimeError("Local planner busy")
                    self._reading = asyncio.current_task()
                    try:
                        item = await anext(source, None)
                    finally:
                        if self._adapters is adapters:
                            self._reading = None
                            owner.last_timing = turn.last_timing
                    check()
                    if item is None:
                        return
                    yield item

        return lines()
