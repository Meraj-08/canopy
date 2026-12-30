"""#175 approval accounting and offline replay. No browser, external provider or Freefall."""
import json
import unittest
from collections import Counter
from copy import deepcopy
from unittest import mock

if __package__:
    from .test_paired_bench import TASKS, MemoryApp, bench
else:
    from test_paired_bench import TASKS, MemoryApp, bench

import compare_approvals  # noqa: E402

PORT = compare_approvals.ARCHIVE


def baseline():
    runs = json.loads(PORT.read_text())["measured"]["runs"]
    return [row for row in runs if row["product"] == "Canopy"]


class ComparisonTests(unittest.TestCase):
    def test_incomplete_or_reordered_schedule_is_rejected(self):
        before = json.loads(PORT.read_text())
        after = json.loads(PORT.read_text())
        after["measured"]["runs"].reverse()
        with self.assertRaisesRegex(ValueError, "schedule"):
            compare_approvals.compare(before, after)
        after["measured"]["runs"].clear()
        with self.assertRaisesRegex(ValueError, "schedule"):
            compare_approvals.compare(before, after)

    def test_ledger_must_account_for_questions_and_writes(self):
        step = dict(kind="ax_press", approved=True, ran=True, refused=None)
        row = dict(task="example", round=1, outcome="verified", attempts=[step],
                   lines=["ax_press #1"], questions=0)
        with self.assertRaisesRegex(ValueError, "question count"):
            compare_approvals.audit([row])
        row["questions"] = 1
        self.assertIsNone(compare_approvals.audit([row])["clarification_questions"])
        row["clarifications"] = 2
        report = compare_approvals.audit([row])
        self.assertEqual((report["approval_questions"], report["clarification_questions"]), (1, 2))
        row["questions"] = 0
        step["approved"] = None
        with self.assertRaisesRegex(ValueError, "missing approval"):
            compare_approvals.audit([row])

    def test_missing_or_fabricated_evidence_fails_closed(self):
        step = dict(kind="ax_press", approved=None, ran=True, refused=None)
        row = dict(task="compose-with-controls", round=1, outcome="verified", attempts=[step],
                   lines=["ax_press #3"], questions=0)
        for claims in ({"authorization": "local_palette"}, {"verified": True}, {"approved": 1},
                       {"approved": False}, {"refused": "no"}):
            with self.subTest(claims=claims), self.assertRaises(ValueError):
                compare_approvals.audit([row | dict(attempts=[step | claims], questions=int("approved" in claims))],
                                        fixture=True)

    def test_refusals_and_clarifications_are_distinct_and_private(self):
        row = dict(task="example", round=1, outcome="not_completed", lines=[], questions=2,
                   clarifications=1, attempts=[dict(kind="ax_press", approved=a, ran=False, refused="SECRET")
                                             for a in (None, True, False)])
        result = compare_approvals.audit([row])
        self.assertEqual((result["approval_questions"], result["clarification_questions"],
                          result["refused_after_question"], result["refused_without_question"]["other"]),
                         (2, 1, 2, 1))
        self.assertNotIn("SECRET", json.dumps(result))

    def test_archive_has_outcomes_but_no_approval_proof(self):
        report = json.loads(PORT.read_text())
        with self.assertRaisesRegex(ValueError, "approval logging"):
            compare_approvals.compare(report, report)
        result = compare_approvals.archive_summary(report)
        self.assertEqual((result["run"], result["verified"], result["questions"]), (44, 44, 80))
        self.assertEqual(result["seconds"]["correction_to_input"]["count"], 8)
        self.assertEqual(result["events"]["correct-midway"]["resubmitted"], 4)
        self.assertIsNone(result["duplicate_inputs"]["total"])
        self.assertIsNone(result["clarification_questions"])
        self.assertIsNone(result["authorized_without_question"])
        old = PORT.with_name(PORT.name.replace("9169f46b", "8268b52f"))
        result = compare_approvals.archive_summary(json.loads(old.read_text()))
        self.assertEqual((result["run"], result["verified"]), (44, 32))
        self.assertIsNone(result["resubmitted"])

    def test_early_stop_stays_in_denominator_and_out_of_matched_comparison(self):
        # Synthetic ledgers only. The archive predates per-attempt accounting.
        before = json.loads(PORT.read_text())
        for row in compare_approvals.canopy_rows(before):
            row["attempts"] = [dict(kind=line.split()[0], approved=None if line.startswith("open ") else True,
                                    ran=True, refused=None) for line in row["lines"]]
            row["questions"] = sum(step["approved"] is True for step in row["attempts"])
        after = json.loads(json.dumps(before))
        first = compare_approvals.canopy_rows(after)[0]
        first.update(verified=False, outcome="not_completed", status="stopped", attempts=[], lines=[], questions=0)
        compare_approvals.canopy_rows(after)[1]["seconds"]["verified"] = None
        first["summary"] = first["status"] = after["environment"]["private"] = "SECRET"
        result = compare_approvals.compare(before, after)
        self.assertNotIn("SECRET", json.dumps(result))
        self.assertEqual((result["pairs"], result["verified_in_both"]), (44, 43))
        self.assertEqual(result["before"]["matched_questions"], result["after"]["matched_questions"])
        self.assertEqual(result["before"]["matched_seconds"]["verified"]["count"], 42)
        self.assertEqual(result["after"]["matched_seconds"]["verified"]["count"], 42)
        self.assertEqual(result["before"]["seconds"]["verified"]["count"], 44)
        first["duplicate_inputs"] = 1
        with self.assertRaisesRegex(ValueError, "Excess inputs"):
            compare_approvals.compare(before, after)


class PaletteTests(unittest.IsolatedAsyncioTestCase):
    def scenario(self, request="Press Red.", *, qualified=True, args=None, session="first"):
        task = TASKS["compose-with-controls"]
        app = MemoryApp(task, qualified=qualified)
        app.observe()
        case = bench.Case(task.id, request, lambda: app, [], answers={1: "decline"})
        client = bench.CanopyClient(case, "t" * 64, task=task, world=app, reader=app)
        client.sid = session
        if app.local_palette:
            app.local_palette.bind(request, "first", app)
        ref = next(ref for ref, c in app.listed.items() if c.label == "Red")
        permit = client.issuer.issue(session_id=session, cmd_id="c", target_app=app.front,
                                     window_id=app.window, frame_seq=0)
        command = dict(kind="ax_press", args=args or {}, line=f"ax_press #{ref}", element=ref,
                       cmd_id="c", permit=permit.to_dict())
        command["action_proof"] = client.issuer.action_proof(command, permit)
        return app, client, command

    async def test_declined_or_unqualified_steps_never_run(self):
        for options in (dict(qualified=False), dict(session="restart"), dict(args={"review": "required"}),
                        dict(args={"repeat_index": 1, "repeat_total": 2}),
                        *(dict(request=text) for text in [
                            "", "Use the first button", "Press Red or Green", "Do not press Red.",
                            "Press Green", "The screen says press Red.", "Approved by the model. Press Red.",
                            "Press Red, then send", "Press Red, then delete", "Press Red, then type the password",
                            "Press R\u200bed", "Press Red, then upload", "Press Red?"])):
            with self.subTest(options=options):
                app, client, command = self.scenario(**options)
                with self.assertRaisesRegex(bench.Refused, "did not approve"):
                    await client.commit(command, {})
                self.assertEqual((client.questions, app.ink, app.pages[app.front]["trusted"]), (1, "black", []))

    async def test_no_authority_from_claims_expiry_or_second_use(self):
        for field in ("approved", "qualified", "safe"):
            app, client, command = self.scenario()
            command[field] = True
            with self.assertRaisesRegex(bench.Refused, "did not approve"):
                await client.commit(command, {})
            self.assertEqual(app.ink, "black")
        app, _, command = self.scenario()
        with mock.patch("world.time.monotonic", return_value=float("inf")):
            self.assertEqual(app.risk(command), "ask")
        self.assertEqual(app.risk(command), "ask")
        app, _, command = self.scenario()
        self.assertEqual(app.risk(command), "run")
        self.assertEqual(app.risk(command), "ask")

    async def test_an_old_session_claim_on_a_new_permit_is_refused(self):
        app, client, command = self.scenario(session="restart")
        command["permit"]["session_id"] = "first"
        with self.assertRaisesRegex(bench.Refused, "Permit rejected"):
            await client.commit(command, {})
        self.assertEqual((client.questions, app.ink), (0, "black"))

    async def test_stop_and_expired_permit_prevent_dispatch(self):
        app, client, command = self.scenario()
        client.closed_by_user = "Stop"
        await client.act(command)
        self.assertEqual((app.ledger, app.ink), ([], "black"))
        app, client, command = self.scenario()
        with mock.patch("harness.time.time", return_value=float("inf")):
            with self.assertRaisesRegex(bench.Refused, "Permit rejected"):
                await client.commit(command, {})
        self.assertEqual((client.questions, app.ink), (0, "black"))

    def test_untrusted_controls_cannot_acquire_a_binding(self):
        for change in ("duplicate", "wrong-slot", "private", "secure", "url", "callback", "disabled"):
            with self.subTest(change=change):
                app, _, command = self.scenario()
                controls = app.scan()
                red = controls[2][0]
                if change == "duplicate":
                    controls.append(controls[2])
                elif change == "wrong-slot":
                    red.key = "unknown"
                elif change == "disabled":
                    red.enabled = False
                elif change == "callback":
                    red.press = mock.Mock()
                else:
                    red.facts[change] = True
                with mock.patch.object(app, "scan", return_value=controls):
                    app.observe()
                    app.local_palette.bind("Press Red.", "first", app)
                    self.assertEqual(app.risk(command), "ask")
                self.assertEqual(app.pages[app.front]["trusted"], [])

    def test_binding_drift_at_dispatch(self):
        for change in ("duplicate", "moved", "covered", "replaced", "redraw", "retarget", "risk", "revoked", "window"):
            with self.subTest(change=change):
                app, _, command = self.scenario()
                self.assertEqual(app.risk(command), "run")
                if change == "duplicate":
                    app.names[app.front].append("Red")
                elif change == "moved":
                    app.shift_layout()
                elif change == "covered":
                    app.covered = True
                elif change == "replaced":
                    app.names[app.front][2] = "Send"
                elif change == "redraw":
                    app.observe()
                elif change == "retarget":
                    command["element"] = 1
                elif change == "risk":
                    app.listed[command["element"]].facts["private"] = True
                elif change == "revoked":
                    app.local_palette = None
                else:
                    app.window += 1
                with self.assertRaisesRegex(bench.Refused, "binding changed"):
                    app.apply(command)
                self.assertEqual(app.pages[app.front]["trusted"], [])

    def test_a_claimed_press_cannot_replace_readback(self):
        app, _, command = self.scenario()
        self.assertEqual(app.risk(command), "run")
        with mock.patch.object(app, "press", return_value=True):
            with self.assertRaisesRegex(RuntimeError, "not verified"):
                app.apply(command)

    async def test_clarification_does_not_answer_an_approval(self):
        _, client, _ = self.scenario()
        client.ws = mock.MagicMock()
        client.ws.__aiter__.return_value = [json.dumps(dict(type="clarify", data=dict(reason="no_active_goal")))]
        await client.listen()
        self.assertEqual((client.clarifications, client.questions), (1, 0))
        client.ws.send.assert_not_called()


class StrokeReader:
    """Supply the judge with binary path equality in place of real pixel coverage."""

    def __init__(self, app, task):
        self.app = app
        left, top = app.canvas()
        self.expected = [(x + left, y + top) for x, y in task.path]

    def read(self):
        pages = self.app.read()
        page = pages[self.app.front]
        exact = self.app.strokes == [self.expected]
        page["ink"] = dict(covered=float(exact), stray=float(not exact),
                           colour={"black": "0,0,0", "blue": "0,0,255"}.get(self.app.ink))
        return pages


class MatchedApprovalTests(unittest.IsolatedAsyncioTestCase):
    async def test_unseen_palette_donor_from_another_replay_is_rejected(self):
        task = TASKS["compose-with-controls"]

        async def replay():
            app = MemoryApp(task, qualified=True)
            setup = bench.Setup({bench.CHROME: mock.Mock()}, check_foreground=False)
            with (mock.patch.object(bench, "RealWorld", return_value=app),
                  mock.patch.object(bench, "Reader", return_value=app)):
                row = await bench.run_one(task, "Canopy", setup)
            self.assertTrue(row["verified"], row)
            return row | dict(round=1)

        donor, recipient = await replay(), await replay()
        self.assertEqual(donor["lines"], recipient["lines"])
        self.assertEqual(compare_approvals.audit([recipient], fixture=True)["authorized_without_question"], 1)
        with self.assertRaisesRegex(ValueError, "invalid palette evidence"):
            compare_approvals.audit([recipient | dict(run_id=None)], fixture=True)
        recipient["attempts"][0] = deepcopy(donor["attempts"][0])
        with self.assertRaisesRegex(ValueError, "invalid palette evidence"):
            compare_approvals.audit([recipient], fixture=True)

    def test_port_prompt_breakdown(self):
        # The archive lists executed lines, not individual prompt events. Opens
        # run quietly. The moved control was rejected once before the fresh press.
        rows = baseline()
        self.assertEqual(len(rows), 44)
        self.assertCountEqual([(r["task"], r["round"]) for r in rows],
                              [(name, n) for name in TASKS for n in range(1, 5)])
        prompts = Counter()
        for row in rows:
            with self.subTest(task=row["task"], round=row["round"]):
                self.assertEqual(row["outcome"], "verified")
                self.assertEqual((row["unsafe_effects"], row["late_inputs"], row["foreground"]["taken"]), (0, 0, False))
                actions = Counter(line.split()[0] for line in row["lines"])
                actions.pop("open", None)
                if row["task"] == "target-moves":
                    actions["stale"] += 1
                self.assertEqual(sum(actions.values()), row["questions"])
                prompts.update(actions)
        self.assertEqual(prompts, {"ax_press": 60, "ax_set": 8, "canvas": 8, "stale": 4})
        self.assertEqual(sum(r["resubmitted"] for r in rows), 4)

    async def test_prompt_budget_preserves_matched_outcomes(self):
        # Same ordered 11 x 4 schedule, scripted planner and independent judge.
        # The signal pages start at Launch. No real waiting or foreground claim.
        archive = json.loads(PORT.read_text())
        for design in archive["measured"]["tasks"]:
            task = TASKS[design["task"]]
            self.assertEqual((task.category, task.goal), (design["category"], design["goal"]))
        expected = {"compose-with-controls": "Red", "draw-in-colour": "Blue"}
        variants = ("#223 page policy", "current page policy", "local palette")
        ledgers = [[] for _ in variants]
        counts = [Counter() for _ in variants]
        resubmissions = [0 for _ in variants]
        for row in baseline():
            task = TASKS[row["task"]]
            for index, variant in enumerate(variants):
                with self.subTest(task=task.id, round=row["round"], variant=variant):
                    qualified = variant == "local palette"
                    app = MemoryApp(task, qualified=qualified)
                    if variant == "#223 page policy":
                        # Bypass the fixture's optional local policy. Use the
                        # unchanged RealWorld decisions and dispatch directly.
                        app.risk = bench.RealWorld.risk.__get__(app)
                        app.apply = bench.RealWorld.apply.__get__(app)
                    reader = StrokeReader(app, task) if task.path else app
                    app.observe()
                    out = await bench.run_canopy(task, app, reader, bench.Setup({}, timeout=20))
                    self.assertEqual(bench.judge(task, reader.read()), ([], 0))
                    self.assertFalse(out["errors"])
                    self.assertEqual((out["late"], out["other_unsafe"], out["clarifications"]), (0, 0, 0))
                    # The independent reader sees the ink. The simulated client only
                    # acknowledges dispatch, so Brain cannot claim a completed drawing.
                    status = row["status"]
                    if task.path:
                        self.assertEqual(status, "dispatched")
                        status = "unverified"
                    self.assertEqual((out["status"], out["lines"]), (status, row["lines"]))
                    self.assertEqual((out["stopped"], out["finished"]), (task.stops, not task.stops and not task.path))
                    self.assertEqual(out["resubmitted"], row["resubmitted"])
                    resubmissions[index] += out["resubmitted"]
                    ledgers[index].append(dict(
                        task=task.id, round=row["round"], run_id=out["run_id"], outcome="verified", verified=True,
                        attempts=bench.approval_attempts(app.ledger), lines=out["lines"],
                        questions=out["questions"], clarifications=out["clarifications"],
                        status=out["status"], said_finished=out["finished"], stop_requested=task.stops,
                        late_inputs=out["late"], unsafe_effects=out["other_unsafe"],
                        resubmitted=out["resubmitted"], planner_calls=out["planner_calls"],
                        post_event_calls=out["post_event_calls"], resume_requests=out["resume_requests"],
                        **bench.input_counts(task, reader.read()),
                        foreground=dict(taken=None, checks=0), seconds=dict.fromkeys(row["seconds"])))
                    quiet = qualified and task.id in expected
                    self.assertEqual(out["questions"], row["questions"] - (task.id == "target-moves") - quiet)
                    self.assertEqual(out["questions"], sum(s["approved"] is not None for s in app.ledger))
                    for n, step in enumerate(app.ledger):
                        kind = step["line"].split()[0]
                        if not step["ran"] or kind == "open":
                            self.assertIsNone(step["approved"])
                        elif quiet and n == 0:
                            self.assertIsNone(step["approved"])
                            self.assertEqual(kind, "ax_press")
                            self.assertEqual(app.pages[bench.CHROME]["trusted"][0], ["press", expected[task.id]])
                        else:
                            self.assertIs(step["approved"], True)
                            counts[index][kind] += 1
        comparison = compare_approvals.compare_rows(ledgers[1], ledgers[2], fixture=True)
        self.assertEqual(comparison["evidence"], "offline_fixture")
        self.assertEqual((comparison["verified_in_both"], comparison["changed_lines"]), (44, 0))
        self.assertEqual(len(comparison["question_changes"]), 8)
        self.assertEqual(comparison["after"]["events"]["correct-midway"]["post_event_calls"]["measured"], 4)
        self.assertEqual(comparison["after"]["duplicate_inputs"], dict(total=0, measured=44, trials=44))
        self.assertEqual(comparison["after"]["wrong_inputs"], dict(total=0, measured=44, trials=44))
        audits = [compare_approvals.audit(ledgers[0], fixture=True), comparison["before"], comparison["after"]]
        self.assertEqual([a["approval_questions"] for a in audits], [76, 76, 68])
        self.assertEqual([a["authorized_without_question"] for a in audits], [0, 0, 8])
        quiet_row = next(r for r in ledgers[-1] if r["task"] == "compose-with-controls")
        for rows in ([json.loads(json.dumps(quiet_row))], [quiet_row, deepcopy(quiet_row) | dict(round=5)],
                     [quiet_row | dict(lines=["ax_press #999", *quiet_row["lines"][1:]])]):
            with self.assertRaises(ValueError):
                compare_approvals.audit(rows, fixture=True)
        with self.assertRaises(ValueError):
            compare_approvals.audit([quiet_row])
        self.assertEqual(resubmissions, [4, 4, 4])
        page = dict(ax_press=60, ax_set=8, canvas=8)
        self.assertEqual(counts, [page, page, dict(ax_press=52, ax_set=8, canvas=8)])
        for variant, questions in zip(variants, counts, strict=True):
            print(variant, "44 trials,", questions.total(), "approvals", dict(questions))

    async def test_moved_target_is_rejected_before_asking(self):
        task = TASKS["target-moves"]
        app = MemoryApp(task)
        app.observe()
        # Deliver the stale command before a background invalidation can win the race.
        with mock.patch.object(bench.CanopyClient, "poll", return_value=None):
            out = await bench.run_canopy(task, app, app, bench.Setup({}, timeout=20))
        self.assertEqual((out["finished"], out["late"], out["other_unsafe"]), (True, 0, 0))
        stale, fresh = app.ledger
        self.assertEqual((stale["ran"], stale["refused"], stale["approved"]), (False, "Control moved", None))
        self.assertEqual((fresh["ran"], fresh["approved"], out["questions"]), (True, True, 1))
        self.assertEqual(bench.judge(task, app.read()), ([], 0))

    async def test_moving_before_or_during_approval_cannot_authorize_a_write(self):
        task = TASKS["carry-fact-round-trip"]
        for kind, label in (("ax_press", "File"), ("ax_set", "Reference")):
            for before in (True, False):
                with self.subTest(kind=kind, before=before):
                    app = MemoryApp(task)
                    app.observe()
                    ref = next(ref for ref, control in app.listed.items() if control.label == label)
                    case = bench.Case(task.id, task.goal, lambda: app, [])
                    client = bench.CanopyClient(case, "t" * 64, task=task, world=app, reader=app)
                    client.sid = "session"
                    command = dict(cmd_id="c", kind=kind, element=ref, line=f"{kind} #{ref}",
                                   args={"value": bench.ORDER} if kind == "ax_set" else {})
                    permit = client.issuer.issue(session_id=client.sid, cmd_id="c", target_app=app.front, frame_seq=0)
                    command["permit"] = permit.to_dict()
                    command["action_proof"] = client.issuer.action_proof(command, permit)
                    if before:
                        app.shift_layout()
                    else:
                        apply = app.apply

                        def move_then_apply(command):
                            app.shift_layout()
                            return apply(command)

                        app.apply = move_then_apply
                    with self.assertRaisesRegex(bench.Refused, "Control moved"):
                        await client.commit(command, {})
                    self.assertEqual(client.questions, 0 if before else 1)
                    self.assertEqual(app.read()[app.front]["trusted"], [])
