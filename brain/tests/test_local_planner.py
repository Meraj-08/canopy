"""Offline scoped planning. Synthetic SSE streams and a disposable loopback socket."""
import asyncio
import json
import unittest
from contextlib import aclosing
from dataclasses import replace
from unittest.mock import AsyncMock

import httpx

from canopy_brain.app_notes import AppNotesRouter, AppNotesWindowChanged, read_app_notes, task_app_notes
from canopy_brain.egress.policy import EgressViolation
from canopy_brain.providers import (
    BudgetExceededError, ImageRouteError, InterruptedPlannerReply, UnexpectedToolCallError,
    parse_provider_spec,
)
from canopy_brain.realtime.live_contract import LiveScope
from canopy_brain.realtime.local_planner import LocalPlanner
from canopy_brain.server import BrainSession
from canopy_brain.sharing import ScreenPrompt, THIS_MAC

if __package__:
    from .test_connection_reuse import first_step
    from .test_provider_streaming import Body, DONE, delta, event
else:
    from test_connection_reuse import first_step
    from test_provider_streaming import Body, DONE, delta, event

PRIMARY = "ollama:lab:8b"
BACKUP = "lmstudio:lab/backup"
SCOPE = LiveScope("test.editor", 1, "task", "grant", 2, PRIMARY)


def reply(text="focus #1"):
    return httpx.Response(200, stream=Body(delta(text), DONE), headers={"Set-Cookie": "id=1; Path=/"})


class LocalPlanning(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.requests = []
        self.audit = []
        self.current = True

    def install(self, *routes, handle=None, transport=None, **options):
        async def respond(request):
            self.requests.append(request)
            return await handle(request) if handle else reply()

        specs = [parse_provider_spec(r) if isinstance(r, str) else r for r in routes or (PRIMARY,)]
        self.router = AppNotesRouter(specs, transport=transport or httpx.MockTransport(respond), **options)
        self.planner = LocalPlanner(self.router)

        async def cleanup(planner, router):
            await asyncio.gather(*planner.close(), *router.close_connections())

        self.addAsyncCleanup(cleanup, self.planner, self.router)

    async def prepare(self, **options):
        params = dict(prompt="fresh", system="plan", frame_jpeg=None, scope=SCOPE,
                      still_current=lambda: self.current, on_submit=self.audit.append)
        return await self.planner.prepare_plan_lines(**(params | options))

    async def plan(self, **options):
        name, lines, _ = await self.router.collect_plan(await self.prepare(**options))
        return name, lines

    async def test_exact_local_model_and_no_history_or_credentials(self):
        for route, port in ((PRIMARY, 11434), (BACKUP, 1234), ("vllm:lab/served", 8000)):
            with self.subTest(route=route):
                self.install(route, local_only=True)
                scope = replace(SCOPE, provider=route)
                with self.router.task_scope():
                    await self.plan(scope=scope, prompt="previous")
                    self.assertEqual(await self.plan(scope=scope), (route, ["focus #1"]))
                request = self.requests[-1]
                self.assertEqual(str(request.url), f"http://127.0.0.1:{port}/v1/chat/completions")
                self.assertNotIn("authorization", request.headers)
                self.assertNotIn("cookie", request.headers)
                payload = json.loads(request.content)
                self.assertEqual(payload["model"], route.partition(":")[2])
                self.assertEqual(payload["messages"], [
                    {"role": "system", "content": "plan"}, {"role": "user", "content": "fresh"},
                ])
                self.assertEqual(self.audit[-2:], [route, route])
                self.assertEqual(self.router.budget.calls, 2)
                self.assertTrue(self.router.last_timing["ok"])
                self.assertEqual(self.router.local_health(), {route: "healthy"})

    async def test_socket_reuse_only_within_scope_then_opt_out(self):
        stub = await self.enterAsyncContext(first_step.Stub(0, 0, 0))
        stub.replies = ["focus #1"] * 5
        self.install(transport=first_step.Loopback(stub.port))
        await self.plan()
        self.assertIs(self.router.last_timing["connection_reused"], False)
        await self.plan()
        self.assertIs(self.router.last_timing["connection_reused"], True)
        self.assertEqual((stub.connections, stub.requests), (1, 2))
        await self.plan(scope=replace(SCOPE, window_id=3))
        self.assertIs(self.router.last_timing["connection_reused"], False)
        self.assertEqual(stub.connections, 2)
        await asyncio.gather(*self.planner.close())
        # Opt-out uses the unmodified session router.
        for _ in range(2):
            await self.router.stream_plan(prompt="ordinary")
        self.assertEqual((stub.connections, stub.requests), (4, 5))

    async def test_unsafe_or_mixed_chain_blocked_before_any_submission(self):
        for route in ("openai:fixture", "ollama:sk-fixture", parse_provider_spec(BACKUP, key_env="FIXTURE_KEY"),
                      parse_provider_spec(BACKUP, base_url="http://192.0.2.1/v1"),
                      parse_provider_spec(BACKUP, base_url="http://user:fixture@127.0.0.1/v1")):
            with self.subTest(route=route), self.assertRaises(EgressViolation):
                self.install(PRIMARY, route)
        self.assertEqual((self.requests, self.audit), ([], []))

    async def test_prepared_reply_does_not_follow_route_edits_or_rebinding(self):
        for change in ("model", "backup", "stop", "scope"):
            self.install(PRIMARY, BACKUP)
            source = await self.prepare()
            if change == "model":
                self.router.specs[0] = parse_provider_spec("ollama:different")
            elif change == "backup":
                self.router.adapters[1].spec = parse_provider_spec("openai:fixture")
            elif change == "stop":
                self.planner.close()
            else:
                await (await self.prepare(scope=replace(SCOPE, task_id="new"))).aclose()
            with self.subTest(change=change), self.assertRaises(EgressViolation):
                await anext(source)
        self.assertEqual((self.requests, self.audit), ([], []))

    async def test_incomplete_or_stale_scope_cannot_send(self):
        self.install()
        for scope in (replace(SCOPE, scope_id=None), replace(SCOPE, display_id=None),
                      replace(SCOPE, app_id=""), replace(SCOPE, provider=BACKUP)):
            with self.assertRaises(EgressViolation):
                await self.plan(scope=scope)
        self.current = False
        with self.assertRaises(EgressViolation):
            await self.plan()
        self.assertEqual((self.requests, self.audit), ([], []))

    async def test_timeout_releases_stream_and_uses_only_selected_local_backup(self):
        stalled = Body(asyncio.Event())

        async def handle(request):
            if request.url.port == 11434:
                return httpx.Response(200, stream=stalled)
            self.assertEqual(stalled.closed, 1)
            return reply()

        self.install(PRIMARY, BACKUP, handle=handle)
        self.assertEqual(await self.plan(timeout_s=0.4), (BACKUP, ["focus #1"]))
        self.assertEqual(self.audit, [PRIMARY, BACKUP])
        self.assertEqual(self.router.local_health(), {PRIMARY: "retry", BACKUP: "healthy"})
        self.assertEqual(self.router.budget.calls, 2)
        self.assertEqual([r.url.port for r in self.requests], [11434, 1234])

    async def test_timeout_and_partial_disconnect_never_replay(self):
        for end, error in ((asyncio.Event(), TimeoutError), (httpx.ReadError("closed"), InterruptedPlannerReply)):
            body = Body(delta("foc"), end)

            async def handle(_):
                return httpx.Response(200, stream=body)

            self.install(PRIMARY, BACKUP, handle=handle)
            with self.assertRaises(error):
                await self.plan(timeout_s=0.1)
            self.assertEqual(body.closed, 1)
        self.assertEqual(self.audit, [PRIMARY, PRIMARY])
        self.assertEqual(len(self.requests), 2)

    async def test_target_change_during_failure_prevents_backup(self):
        async def handle(_):
            self.current = False
            return httpx.Response(503)

        self.install(PRIMARY, BACKUP, handle=handle)
        with self.assertRaises(EgressViolation):
            await self.plan()
        self.assertEqual(self.audit, [PRIMARY])
        self.assertEqual(len(self.requests), 1)

    async def test_route_switch_during_preparation_cannot_send(self):
        self.install(PRIMARY, BACKUP)

        async def switch():
            self.router.specs[1] = parse_provider_spec("openai:fixture")

        self.router.before_planner_turn = switch
        with self.assertRaises(EgressViolation):
            await self.plan()
        self.assertEqual((self.requests, self.audit), ([], []))

    async def test_failed_audit_blocks_both_recipients(self):
        self.install(PRIMARY, BACKUP)

        def reject(name):
            raise RuntimeError("fixture")

        with self.assertRaises(EgressViolation):
            await self.plan(on_submit=reject)
        self.assertEqual(self.requests, [])
        self.assertEqual(self.router.budget.calls, 0)

    async def test_scope_lost_before_first_line_discards_success(self):
        async def handle(_):
            self.current = False
            return reply()

        self.install(PRIMARY, BACKUP, handle=handle)
        with self.assertRaises(EgressViolation):
            await self.plan()
        self.assertEqual(self.audit, [PRIMARY])

    async def test_no_stale_lines_even_when_buffered(self):
        async def handle(_):
            return reply("focus #1\nfocus #2\n")

        self.install(handle=handle)
        async with aclosing(await self.prepare()) as source:
            self.assertEqual((await anext(source))[1], "focus #1")
            self.current = False
            with self.assertRaises(EgressViolation):
                await anext(source)

    async def test_stop_cancels_in_flight_turn(self):
        started = asyncio.Event()

        async def handle(_):
            started.set()
            await asyncio.Event().wait()

        self.install(PRIMARY, BACKUP, handle=handle)
        task = asyncio.create_task(self.plan())
        async with asyncio.timeout(2):
            await started.wait()
            await asyncio.gather(*self.planner.close())
            with self.assertRaises(asyncio.CancelledError):
                await task
        self.assertEqual(self.audit, [PRIMARY])
        self.assertEqual(self.router.budget.failed_attempts, 1)

    async def test_sharing_budget_and_audit_stay_on_task_router(self):
        self.install(sharing=lambda _: (False, False))
        self.router.on_planner_success = AsyncMock()
        await self.plan(prompt=ScreenPrompt("basic", "withheld"))
        self.router.on_planner_success.assert_awaited_once_with(PRIMARY)
        self.assertNotIn(b"withheld", self.requests[0].content)
        with self.assertRaises(EgressViolation):
            await self.plan(frame_jpeg=b"synthetic")
        self.router.budget.max_calls = 1
        with self.assertRaises(BudgetExceededError):
            await self.plan()
        self.assertEqual(self.audit, [PRIMARY])
        self.assertEqual(len(self.requests), 1)

    async def test_notes_require_current_scope_and_do_not_persist_in_warm_client(self):
        self.install()
        session = BrainSession(target_app=SCOPE.app_id)
        session.scope_id = SCOPE.scope_id
        notes = read_app_notes(dict(bundle=SCOPE.app_id, notes=["Use short labels"]), session)
        self.assertIsNotNone(notes)
        with self.router.task_scope():
            with task_app_notes(notes):
                await self.plan(prompt="{}")
                self.assertEqual(self.router.notes_company, THIS_MAC)
                session.scope_id = "other"
                with self.assertRaises(AppNotesWindowChanged):
                    await self.plan(prompt="{}")
            session.scope_id = SCOPE.scope_id
            await self.plan(prompt="{}")
        first, second = self.requests
        self.assertIn(b"Use short labels", first.content)
        self.assertNotIn(b"Use short labels", second.content)

    async def test_picture_retry_rechecks_frame_even_with_unchanged_ax_snapshot(self):
        session = BrainSession(target_app=SCOPE.app_id)
        session.latest_frame_seq = 1
        snapshot = session._subscription_snapshot()

        async def handle(request):
            if len(self.requests) == 1:
                session.latest_frame_seq = 2
                raise httpx.ConnectError("connection failed", request=request)
            return reply()

        self.install(PRIMARY, BACKUP, handle=handle, subscription_snapshot=session._subscription_snapshot)
        with self.assertRaisesRegex(EgressViolation, "Local planning scope changed"):
            await self.plan(frame_jpeg=b"synthetic", still_current=lambda: session.latest_frame_seq == 1)
        self.assertEqual(session._subscription_snapshot(), snapshot)
        self.assertEqual(len(self.requests), 1)
        self.assertEqual(self.audit, [PRIMARY])
        self.assertEqual(self.router.budget.reservations[-1].status, "released")

    async def test_current_picture_retry_keeps_one_audit(self):
        async def handle(request):
            if len(self.requests) == 1:
                raise httpx.ConnectError("connection failed", request=request)
            return reply()

        self.install(PRIMARY, BACKUP, handle=handle)
        self.assertEqual(await self.plan(frame_jpeg=b"synthetic"), (PRIMARY, ["focus #1"]))
        self.assertEqual(len(self.requests), 2)
        self.assertEqual(self.audit, [PRIMARY])

    async def test_picture_never_follows_text_backup(self):
        async def handle(_):
            return httpx.Response(503)

        self.install(PRIMARY, BACKUP, handle=handle)
        with self.assertRaises(ImageRouteError):
            await self.plan(frame_jpeg=b"synthetic")
        self.assertEqual(self.audit, [PRIMARY])
        self.assertEqual(len(self.requests), 1)

    async def test_redirect_tool_or_reported_model_change_blocks_fallback(self):
        for response, error in (
            (httpx.Response(307, headers={"Location": "https://example.invalid"}), EgressViolation),
            (reply("canopy_act"), UnexpectedToolCallError),
            (httpx.Response(200, stream=Body(event({"model": "different", "choices": [
                {"delta": {"content": "focus #1\n"}}]}), DONE)), EgressViolation),
        ):
            async def handle(_):
                return response

            self.install(PRIMARY, BACKUP, handle=handle)
            with self.assertRaises(error):
                await self.plan()
        self.assertEqual(self.audit, [PRIMARY] * 3)
        self.assertEqual(len(self.requests), 3)
