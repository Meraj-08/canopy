"""Deterministic offline tests for Skydive P0 speed improvements:
1. Safe multi-step action batching + early-halt semantics.
2. Compact AX observation delta encode/decode + desync/window-change fallback.
3. Warm Codex subscription session reuse, idle timeout eviction, and Stop cleanup.
"""

from __future__ import annotations

import asyncio
import json
import unittest
from types import SimpleNamespace
from unittest.mock import patch

from canopy_brain.capture.vision import VisualMemory
from canopy_brain.action_batch import (
    ALWAYS_SAFE_BATCH_KINDS,
    ActionBatch,
    NEVER_BATCH_KINDS,
    classify_batch_step,
    execute_safe_batch,
)
from canopy_brain.ax_delta import (
    AXDeltaDecoder,
    AXDeltaDesyncError,
    AXDeltaEncoder,
    AXSnapshotKey,
)
from canopy_brain.commands import Command, CommandKind as K, parse_command
from canopy_brain.dispatch import DispatchCertainty
from canopy_brain.protocol import AXElement, ExecutionMode
from canopy_brain.recovery import describe_with_delta
from canopy_brain.safety import PrivacyShield
from canopy_brain.subscription_codex import (
    CodexSubscriptionAdapter,
    SubprocessCodexTransport,
)
from test_subscription_codex import FakeCodexTransport, make_standard_handler


def _el(
    ref: int,
    role: str = "AXButton",
    label: str = "OK",
    *,
    enabled: bool = True,
    focused: bool = False,
    secure: bool = False,
    ambiguous: bool = False,
) -> AXElement:
    return AXElement(
        ref=ref,
        role=role,
        label=label,
        frame=(float(ref * 20), 40.0, 100.0, 32.0),
        enabled=enabled,
        focused=focused,
        secure=secure,
        ambiguous=ambiguous,
    )


class TestSafeActionBatching(unittest.IsolatedAsyncioTestCase):
    def test_classify_safe_vs_approval_required(self) -> None:
        self.assertNotIn(K.ANSWER, ALWAYS_SAFE_BATCH_KINDS)
        self.assertTrue(ALWAYS_SAFE_BATCH_KINDS.isdisjoint(NEVER_BATCH_KINDS))
        self.assertTrue(classify_batch_step(parse_command("focus #1")).safe)
        self.assertTrue(classify_batch_step(parse_command("scroll 100 100 0 -120")).safe)
        self.assertTrue(classify_batch_step(parse_command('move_window "Finder" left')).safe)
        self.assertTrue(classify_batch_step(parse_command('verify "Toolbar"')).safe)
        self.assertTrue(classify_batch_step(parse_command('menu "View" "Show Sidebar"')).safe)
        self.assertTrue(classify_batch_step(parse_command("press shift+right x2")).safe)
        self.assertTrue(
            classify_batch_step(
                parse_command("ax_press #2"),
                control=_el(2, label="Show Toolbar"),
            ).safe
        )

        # Approval-requiring / mutating / non-allowlisted commands never batch.
        for line in (
            'type "hello"',
            'ax_set #1 "hello"',
            'open "Safari"',
            "new_document",
            "click #1",
            'menu "File" "Delete"',
            "press cmd+w",
            'done "finished"',
        ):
            verdict = classify_batch_step(parse_command(line))
            self.assertFalse(verdict.safe, line)
            self.assertTrue(verdict.requires_approval, line)

        # Secure, ambiguous, disabled, and explicit review=required always halt.
        self.assertFalse(
            classify_batch_step(parse_command("focus #1"), control=_el(1, secure=True)).safe
        )
        self.assertFalse(
            classify_batch_step(parse_command("focus #1"), control=_el(1, ambiguous=True)).safe
        )
        self.assertFalse(
            classify_batch_step(parse_command("focus #1"), control=_el(1, enabled=False)).safe
        )
        flagged = Command(K.FOCUS, "focus #1", {"review": "required"}, element_ref=1)
        verdict = classify_batch_step(flagged)
        self.assertFalse(verdict.safe)
        self.assertTrue(verdict.requires_approval)

    def test_batch_size_cap_and_split_safe_prefix(self) -> None:
        cmds = tuple(parse_command(f"focus #{i}") for i in range(1, 7))
        with self.assertRaises(ValueError):
            ActionBatch(cmds, max_size=5)

        mixed = ActionBatch(
            (
                parse_command("focus #1"),
                parse_command("scroll 10 10 0 -100"),
                parse_command('type "secret"'),
                parse_command('verify "done"'),
            )
        )
        safe, remaining, verdict = mixed.split_safe_prefix()
        self.assertEqual([c.kind for c in safe], [K.FOCUS, K.SCROLL])
        self.assertEqual([c.kind for c in remaining], [K.TYPE, K.VERIFY])
        self.assertIsNotNone(verdict)
        self.assertTrue(verdict.requires_approval)

    async def test_execute_batch_runs_consecutive_safe_steps(self) -> None:
        ran: list[str] = []

        async def executor(cmd: Command) -> dict:
            ran.append(cmd.raw)
            return {"ok": True, "status": "verified", "evidence": "ok"}

        batch = ActionBatch(
            (
                parse_command("focus #1"),
                parse_command("scroll 100 100 0 -200"),
                parse_command('menu "View" "Show Sidebar"'),
            )
        )
        result = await execute_safe_batch(batch, executor)
        self.assertTrue(result.all_succeeded)
        self.assertEqual(result.executed_count, 3)
        self.assertEqual(len(ran), 3)
        self.assertEqual(result.remaining, [])

    async def test_execute_batch_halts_on_stop_target_approval_and_failure(self) -> None:
        # 1. Stop mid-batch
        stopped = False
        ran: list[str] = []

        async def stop_after_first(cmd: Command) -> dict:
            nonlocal stopped
            ran.append(cmd.raw)
            stopped = True
            return {"ok": True, "status": "verified", "evidence": "ok"}

        batch = ActionBatch((parse_command("focus #1"), parse_command("focus #2")))
        res = await execute_safe_batch(batch, stop_after_first, stop_check=lambda: stopped)
        self.assertTrue(res.halted)
        self.assertEqual(res.halt_reason, "stopped")
        self.assertEqual(res.executed_count, 1)
        self.assertEqual([c.raw for c in res.remaining], ["focus #2"])

        # 2. Target mismatch before second step
        target_ok = True

        async def shift_window(cmd: Command) -> dict:
            nonlocal target_ok
            target_ok = False
            return {"ok": True, "status": "verified", "evidence": "ok"}

        res2 = await execute_safe_batch(batch, shift_window, target_check=lambda: target_ok)
        self.assertTrue(res2.halted)
        self.assertEqual(res2.halt_reason, "target_mismatch")
        self.assertEqual(res2.executed_count, 1)

        # 3. Approval-requiring step stops before executing
        approval_batch = ActionBatch(
            (
                parse_command("focus #1"),
                parse_command('type "hello"'),
                parse_command('verify "hello"'),
            )
        )
        executed_cmds: list[str] = []

        async def record(cmd: Command) -> dict:
            executed_cmds.append(cmd.raw)
            return {"ok": True, "status": "verified", "evidence": "ok"}

        res3 = await execute_safe_batch(approval_batch, record)
        self.assertTrue(res3.halted)
        self.assertTrue(res3.requires_approval)
        self.assertEqual(executed_cmds, ["focus #1"])
        self.assertEqual([c.kind for c in res3.remaining], [K.TYPE, K.VERIFY])

        # 4. Uncertain delivery halts immediately
        async def uncertain(cmd: Command) -> dict:
            return {
                "ok": False,
                "status": "timeout",
                "dispatch_certainty": DispatchCertainty.POSSIBLY_SENT,
                "_delivery_unknown": True,
            }

        res4 = await execute_safe_batch(batch, uncertain)
        self.assertTrue(res4.halted)
        self.assertEqual(res4.halt_reason, "timeout")
        self.assertEqual(res4.executed_count, 1)
        self.assertEqual([c.raw for c in res4.remaining], ["focus #2"])


class TestAXDeltaEncoding(unittest.TestCase):
    def _sample_controls(self, count: int = 20) -> list[dict]:
        return [
            {
                "ref": i,
                "role": "AXButton",
                "label": f"Control Number {i}",
                "focused": i == 1,
                "enabled": True,
                "ambiguous": False,
                "frame": [float(i * 10), 20.0, 80.0, 24.0],
            }
            for i in range(1, count + 1)
        ]

    def test_delta_roundtrip_and_size_savings(self) -> None:
        enc = AXDeltaEncoder()
        dec = AXDeltaDecoder()
        key = AXSnapshotKey(app="com.apple.TextEdit", window_id=101, display_id=1, display_scale=2.0)

        c1 = self._sample_controls(25)
        p1 = enc.encode(observation_id=1, key=key, controls=c1)
        self.assertEqual(p1["mode"], "full")
        self.assertEqual(dec.decode(p1), c1)

        # Turn 2: 1 updated, 1 removed, 1 added
        c2 = [dict(c) for c in c1 if c["ref"] != 25]
        c2[0]["focused"] = False
        c2[1]["focused"] = True
        c2.append(
            {
                "ref": 26,
                "role": "AXStaticText",
                "label": "Saved",
                "focused": False,
                "enabled": True,
                "ambiguous": False,
                "frame": [10.0, 50.0, 60.0, 18.0],
            }
        )
        p2 = enc.encode(observation_id=2, key=key, controls=c2)
        self.assertEqual(p2["mode"], "delta")
        self.assertLess(len(json.dumps(p2)), len(json.dumps(p1)) // 2)
        self.assertEqual(dec.decode(p2), c2)

        # Turn 3: unchanged controls -> empty compact delta
        p3 = enc.encode(observation_id=3, key=key, controls=c2)
        self.assertEqual(p3["mode"], "delta")
        self.assertEqual(p3["added"], [])
        self.assertEqual(p3["updated"], [])
        self.assertEqual(p3["removed"], [])
        self.assertEqual(dec.decode(p3), c2)
        self.assertEqual(enc.full_count, 1)
        self.assertEqual(enc.delta_count, 2)

    def test_window_change_rewind_and_force_full_fallback(self) -> None:
        enc = AXDeltaEncoder()
        k1 = AXSnapshotKey(app="com.apple.TextEdit", window_id=101, display_id=1, display_scale=2.0)
        k2 = AXSnapshotKey(app="com.apple.TextEdit", window_id=202, display_id=1, display_scale=2.0)
        controls = self._sample_controls(10)

        self.assertEqual(enc.encode(observation_id=1, key=k1, controls=controls)["mode"], "full")
        self.assertEqual(enc.encode(observation_id=2, key=k2, controls=controls)["mode"], "full")
        self.assertEqual(enc.encode(observation_id=2, key=k2, controls=controls)["mode"], "full")
        self.assertEqual(
            enc.encode(observation_id=3, key=k2, controls=controls, force_full=True)["mode"],
            "full",
        )

    def test_decoder_detects_desync_conditions(self) -> None:
        enc = AXDeltaEncoder()
        dec = AXDeltaDecoder()
        key = AXSnapshotKey(app="com.apple.Finder", window_id=7)
        controls = self._sample_controls(10)
        p1 = enc.encode(observation_id=1, key=key, controls=controls)
        updated = [dict(c) for c in controls]
        updated[0]["label"] = "Changed"
        p2 = enc.encode(observation_id=2, key=key, controls=updated)

        # Delta with no baseline
        with self.assertRaises(AXDeltaDesyncError):
            dec.decode(p2)

        dec.decode(p1)

        # Wrong base observation id
        bad_base = dict(p2, base_observation_id=99)
        with self.assertRaises(AXDeltaDesyncError):
            dec.decode(bad_base)

        # Wrong digest
        bad_digest = dict(p2, digest="0000000000000000")
        with self.assertRaises(AXDeltaDesyncError):
            dec.decode(bad_digest)

        # Unknown removed ref
        bad_removed = dict(p2, removed=[999])
        with self.assertRaises(AXDeltaDesyncError):
            dec.decode(bad_removed)

    def test_describe_with_delta_isolates_redacted_and_shared_encoders(self) -> None:
        elements = {i: _el(i, role="AXStaticText", label=f"Draft Note {i}") for i in range(1, 16)}
        session = SimpleNamespace(
            mode=ExecutionMode.DRIVE,
            active_app="com.apple.TextEdit",
            observed_window_id=10,
            bound_display_id=1,
            bound_display_scale=2.0,
            scan_status="complete",
            transient_layer="",
            window_text=None,
            window_text_withheld=False,
            vision=VisualMemory(),
            memory_text="",
            privacy=PrivacyShield(),
            local_only=False,
            observation_id=1,
            elements=elements,
            has_secure_control=lambda: False,
            shares_window=lambda: True,
        )
        redacted_enc = AXDeltaEncoder()
        shared_enc = AXDeltaEncoder()

        with patch("canopy_brain.recovery.private_window", return_value=False):
            p1 = describe_with_delta(session, redacted_enc, shared_enc, [], "edit")
            session.observation_id = 2
            p2 = describe_with_delta(session, redacted_enc, shared_enc, [], "edit")

        r1 = json.loads(str(p1))
        s1 = json.loads(p1.shared)
        r2 = json.loads(str(p2))
        s2 = json.loads(p2.shared)
        self.assertEqual(r1["ax"]["mode"], "full")
        self.assertEqual(s1["ax"]["mode"], "full")
        self.assertEqual(r2["ax"]["mode"], "delta")
        self.assertEqual(s2["ax"]["mode"], "delta")
        # Redacted baseline must never leak shared static text labels.
        self.assertEqual(r1["ax"]["controls"][0]["label"], "")
        self.assertTrue(s1["ax"]["controls"][0]["label"].startswith("Draft Note"))

    def test_describe_with_delta_local_only_does_not_pollute_redacted_encoder(self) -> None:
        elements = {i: _el(i, role="AXStaticText", label=f"Draft Note {i}") for i in range(1, 16)}
        session = SimpleNamespace(
            mode=ExecutionMode.DRIVE,
            active_app="com.apple.TextEdit",
            observed_window_id=10,
            bound_display_id=1,
            bound_display_scale=2.0,
            scan_status="complete",
            transient_layer="",
            window_text=None,
            window_text_withheld=False,
            vision=VisualMemory(),
            memory_text="",
            privacy=PrivacyShield(),
            local_only=True,
            observation_id=1,
            elements=elements,
            has_secure_control=lambda: False,
            shares_window=lambda: False,
        )
        redacted_enc = AXDeltaEncoder()

        with patch("canopy_brain.recovery.private_window", return_value=False):
            local_payload = json.loads(
                describe_with_delta(session, redacted_enc, None, [], "edit")
            )
            self.assertEqual(local_payload["ax"]["mode"], "full")
            self.assertTrue(local_payload["ax"]["controls"][0]["label"].startswith("Draft Note"))
            # redacted_encoder must remain completely untouched after a local_only turn.
            self.assertEqual(redacted_enc.full_count, 0)
            self.assertEqual(redacted_enc.delta_count, 0)

            session.local_only = False
            session.observation_id = 2
            remote_prompt = describe_with_delta(session, redacted_enc, None, [], "edit")
            remote_payload = json.loads(str(remote_prompt))
            self.assertEqual(remote_payload["ax"]["mode"], "full")
            self.assertEqual(remote_payload["ax"]["controls"][0]["label"], "")
            self.assertEqual(redacted_enc.full_count, 1)


class TestWarmCodexSessionReuse(unittest.IsolatedAsyncioTestCase):
    def _make_adapter(self, handler, *, idle_timeout_s: float = 30.0):
        created: list[FakeCodexTransport] = []

        async def factory(binary: str, env: dict[str, str], cwd: str) -> FakeCodexTransport:
            transport = FakeCodexTransport(handler)
            created.append(transport)
            return transport

        adapter = CodexSubscriptionAdapter(
            binary_path="/usr/bin/true",
            transport_factory=factory,
            idle_timeout_s=idle_timeout_s,
        )
        return adapter, created

    def test_invalid_idle_timeout_rejected(self) -> None:
        with self.assertRaises(ValueError):
            CodexSubscriptionAdapter(binary_path="/usr/bin/true", idle_timeout_s=0)
        with self.assertRaises(ValueError):
            CodexSubscriptionAdapter(binary_path="/usr/bin/true", idle_timeout_s=-5)

    async def test_reuses_warm_transport_across_turns(self) -> None:
        handler, state = make_standard_handler()
        adapter, created = self._make_adapter(handler, idle_timeout_s=30.0)
        try:
            await adapter.discover()
            self.assertTrue(adapter.is_warm)
            self.assertEqual(adapter.cold_starts, 1)

            out1 = await adapter.complete(
                model="gpt-5.4",
                system="plan",
                user="step 1",
                images=[],
                allow_provider_managed_billing=True,
            )
            out2 = await adapter.complete(
                model="gpt-5.4",
                system="plan",
                user="step 2",
                images=[],
                allow_provider_managed_billing=True,
            )
            self.assertTrue(out1)
            self.assertTrue(out2)
            self.assertEqual(len(created), 1)
            self.assertEqual(adapter.cold_starts, 1)
            self.assertGreaterEqual(adapter.warm_reuses, 2)
            self.assertEqual(len(state["thread_starts"]), 2)
            self.assertEqual(len(state["turn_starts"]), 2)
        finally:
            await adapter.aclose()
        self.assertFalse(adapter.is_warm)
        self.assertTrue(created[0].closed)

    async def test_idle_timeout_evicts_and_restarts_cleanly(self) -> None:
        handler, _ = make_standard_handler()
        adapter, created = self._make_adapter(handler, idle_timeout_s=0.05)
        try:
            await adapter.discover()
            await adapter.complete(
                model="gpt-5.4",
                system="plan",
                user="first",
                images=[],
                allow_provider_managed_billing=True,
            )
            self.assertEqual(len(created), 1)
            await asyncio.sleep(0.12)
            self.assertFalse(adapter.is_warm)
            self.assertTrue(created[0].closed)
            self.assertGreaterEqual(adapter.idle_evictions, 1)

            await adapter.complete(
                model="gpt-5.4",
                system="plan",
                user="after idle",
                images=[],
                allow_provider_managed_billing=True,
            )
            self.assertEqual(len(created), 2)
            self.assertEqual(adapter.cold_starts, 2)
        finally:
            await adapter.aclose()

    async def test_stop_kills_subprocess_and_cancels_idle_timer(self) -> None:
        handler, _ = make_standard_handler()
        adapter, created = self._make_adapter(handler, idle_timeout_s=60.0)
        await adapter.discover()
        self.assertTrue(adapter.is_warm)
        await adapter.stop()
        self.assertFalse(adapter.is_warm)
        self.assertIsNone(adapter._idle_timer)
        self.assertTrue(created[0].closed)

        # Verify subprocess transport stop path invokes kill() on process group.
        killed = False

        class DummyProcTransport(SubprocessCodexTransport):
            def __init__(self) -> None:
                self._closed = False
                self._proxy = None
                self._stderr_drain = None

            def kill(self) -> None:
                nonlocal killed
                killed = True

            async def aclose(self) -> None:
                self._closed = True

        adapter2 = CodexSubscriptionAdapter(binary_path="/usr/bin/true", idle_timeout_s=60.0)
        dummy = DummyProcTransport()
        adapter2._client = SimpleNamespace(
            _transport=dummy,
            _closed=False,
            tool_event_seen=False,
            aclose=dummy.aclose,
        )
        await adapter2.stop()
        self.assertTrue(killed)
        self.assertTrue(dummy._closed)

    async def test_complete_evicts_idle_client_before_in_flight_flag(self) -> None:
        handler, _ = make_standard_handler()
        adapter, created = self._make_adapter(handler, idle_timeout_s=60.0)
        try:
            await adapter.discover()
            self.assertEqual(len(created), 1)
            # Simulate idle deadline having elapsed before background timer fires.
            adapter._cancel_idle_timer()
            adapter._last_used_monotonic = adapter._last_used_monotonic - 120.0
            await adapter.complete(
                model="gpt-5.4",
                system="plan",
                user="after elapsed idle",
                images=[],
                allow_provider_managed_billing=True,
            )
            self.assertEqual(len(created), 2)
            self.assertTrue(created[0].closed)
            self.assertEqual(adapter.idle_evictions, 1)
            self.assertEqual(adapter.cold_starts, 2)
        finally:
            await adapter.aclose()

    async def test_tool_event_closure_not_counted_as_idle_eviction(self) -> None:
        handler, _ = make_standard_handler()
        adapter, created = self._make_adapter(handler, idle_timeout_s=60.0)
        try:
            await adapter.discover()
            adapter._client.tool_event_seen = True
            await adapter._ensure_connected()
            self.assertEqual(len(created), 2)
            self.assertTrue(created[0].closed)
            self.assertEqual(adapter.idle_evictions, 0)
            self.assertEqual(adapter.cold_starts, 2)
        finally:
            await adapter.aclose()


if __name__ == "__main__":
    unittest.main()
