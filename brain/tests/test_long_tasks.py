"""Scripted cross-app runs. No model or desktop access."""
import asyncio
import sys
from pathlib import Path
from unittest.mock import AsyncMock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from canopy_brain.goal_check import APP_NAMES, task_steps
from canopy_brain.providers import BudgetExceededError, parse_provider_spec
if __package__:
    from .test_general_act import GeneralActFixture, ReviewFixture, button, refused, sent, verified
else:
    from test_general_act import GeneralActFixture, ReviewFixture, button, refused, sent, verified


class LongTasks(GeneralActFixture):
    async def test_local_sequence(self):
        apps = ["Calculator", "TextEdit", "Safari", "Preview"] * 4
        bundles = {name: bundle for bundle, name in APP_NAMES.items()}
        progress = []

        async def update(task):
            progress.append(sum(step["done"] for step in task.steps))

        self.s.on_progress = update
        task = await self.run_goal([], [(verified("Foreground app verified"), [], bundles[a]) for a in apps],
                                   " then ".join("open " + a for a in apps))
        self.assertEqual(task["status"], "completed")
        self.assertEqual(progress, list(range(17)))
        self.assertEqual(len({p["permit_id"] for p in self.permits}), 16)
        self.assertFalse(self.prompts)

    async def test_mixed_layout_progress_compacts_feedback(self):
        plans, outcomes, requests = [], [], []
        for bundle, name in list(APP_NAMES.items())[:6]:
            plans.extend([f'open "{name}"', f'move_window "{name}" left'])
            outcomes.extend([(verified("Foreground app verified"), [], bundle),
                             (verified("AX placement already matched") | {"dispatch_certainty": "not_sent"}, [], bundle)])
            requests.append(f"open {name} then move it left")
        task = await self.run_goal(plans, outcomes, " then ".join(requests))
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual(len(self.prompts), 12)
        self.assertLessEqual(max(len(p["feedback"]) for p in self.prompts), 5)
        self.assertTrue(all(step["done"] for step in task["steps"]))

    async def test_dispatch_cannot_prove_send(self):
        task = await self.run_goal(["ax_press #1", 'done "Sent"'], [(sent(), [button(2)])], "Send the message")
        self.assertEqual(task["status"], "dispatched")
        self.assertFalse(task["steps"][0]["done"])

    async def test_renumbering_does_not_unlock_unproven_input(self):
        task = await self.run_goal(["ax_press #1", "ax_press #2", 'done "ok"'],
                                   [(sent(changed=False), [button(2)])])
        self.assertEqual(task["status"], "dispatched")
        self.assertEqual(len(self.commands), 1)

        self.assertIn("may already have been sent", task["summary"])

    async def test_same_label_on_two_distinct_controls(self):
        from dataclasses import replace
        controls = [button(1, "Next"), replace(button(2, "Next"), frame=(100, 2, 3, 4))]
        self.s.update_elements(controls)
        await self.run_goal(["ax_press #1", "ax_press #2", 'done "ok"'],
                            [(sent(False), controls)] * 2, "Press Next on each card")
        self.assertEqual([c["element"] for c in self.commands], [1, 2])
        self.assertEqual(self.commands[1]["args"]["review"], "required")

    async def test_same_text_in_two_distinct_fields(self):
        from dataclasses import replace
        first = button(1, "City", "AXTextField", focused=True)
        second = replace(button(2, "Town", "AXTextField"), frame=(100, 2, 3, 4))
        after = [replace(first, focused=False), replace(second, focused=True)]
        for result in (sent(), verified("AX selection replacement matched")):
            with self.subTest(result=result):
                self.setUp()
                self.s.update_elements([first, second])
                await self.run_goal(['type "Oslo"', 'type "Oslo"', 'say "Check both"'],
                                    [(result, after)] * 2, "Enter Oslo in both fields")
                self.assertEqual([c["kind"] for c in self.commands], ["type", "type"])

    async def test_unverified_edit_cannot_repeat_via_different_syntax(self):
        editor = button(1, "Draft", "AXTextField", focused=True)
        self.s.update_elements([editor])
        task = await self.run_goal(['type "Friday"', 'ax_set #1 "Friday"', 'done "ok"'],
                                   [(sent(), [editor])], "Write Friday")
        self.assertEqual(task["status"], "dispatched")
        self.assertEqual(len(self.commands), 1)

    async def test_ambiguous_control(self):
        self.s.update_elements([button(ambiguous=True)])
        task = await self.run_goal(["ax_press #1"] * 3, [])
        self.assertEqual(task["status"], "stale")
        self.assertFalse(self.commands)

    async def test_cycle_ignores_renumbering(self):
        def controls(offset):
            return [button(offset + i, f"Section {i}") for i in range(1, 7)]

        self.s.update_elements(controls(0))
        task = await self.run_goal([f"ax_press #{11*i+1}" for i in range(6)],
                                   [(sent(), controls(10*i)) for i in range(1, 7)])
        self.assertIn("Repeated screen", task["summary"])
        self.assertFalse(task["steps"][0]["done"])

    async def test_refusal_and_unrelated_change_never_unlock_an_earlier_press(self):
        task = await self.run_goal(["ax_press #1", "ax_press #2", "ax_press #3", "ax_press #4", 'done "ok"'],
                                   [(sent(False), [button(2, "Other")]),
                                    (refused(retryable=True), [button(3, "Other")]),
                                    (sent(), [button(4)])])
        self.assertEqual([c["element"] for c in self.commands], [1, 2, 3])
        self.assertEqual(task["status"], "dispatched")

    async def test_reviewer_is_asked_again_only_after_a_new_receipt(self):
        tabs = [button(1, "Draft", "AXTab"), button(2, "Sent", "AXTab")]
        self.s.update_elements(tabs)
        task = await self.run_goal(
            ["ax_press #1", 'done "ok"', "incomplete", 'done "ok"', "ax_press #2", 'done "ok"', "complete"],
            [(verified(), tabs)] * 2, "Look at both tabs")
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual([len(p["receipts"]) for p in self.prompts if "final_app" in p], [1, 2])

    async def test_step_sent_by_menu_is_not_confirmed_rather_than_not_done(self):
        controls = [button(1, "Bold")]
        self.s.update_elements(controls)
        task = await self.run_goal(['menu "Format" "Bold"', 'done "ok"', 'done "ok"'], [(sent(), controls)],
                                   'press "Bold" then press "Save"')
        self.assertEqual(task["status"], "dispatched", task)
        self.assertEqual(len(self.commands), 1)
        evidence = self.prompts[-1]["feedback"][-1]["evidence"]
        self.assertIn('Not confirmed: press "Bold"', evidence)
        self.assertNotIn("Not done", evidence)

    async def test_changed_banner_does_not_count_as_progress(self):
        controls = [button(i, f"Section {i}") for i in range(1, 13)]
        self.s.update_elements(controls)
        plans = [f"ax_press #{i}" for i in range(1, 13)]
        outcomes = [(sent(), [*controls, button(50, f"Banner {i}")]) for i in range(12)]
        task = await self.run_goal(plans, outcomes)
        self.assertIn("No task progress", task["summary"])
        self.assertEqual(len(self.commands), 10)

    async def test_stationary_press_sequence_stops_before_ten(self):
        controls = [button(i, f"Section {i}") for i in range(1, 16)]
        self.s.update_elements(controls)
        goal = " then ".join(f'press "Section {i}"' for i in range(1, 16))
        task = await self.run_goal([f"ax_press #{i}" for i in range(1, 16)],
                                   [(sent(changed=False), controls)] * 15, goal)
        self.assertIn("Repeated screen", task["summary"])
        self.assertEqual(len(self.commands), 5)
        self.assertFalse(any(step["done"] for step in task["steps"]))

    async def test_same_control_change_keeps_press_sequence_alive_without_checking_it_off(self):
        controls = [button(i, f"Section {i}") for i in range(1, 16)]
        self.s.update_elements(controls)
        outcomes = []
        for i in range(1, 16):
            controls[i - 1] = button(i, f"Section {i}", enabled=False)
            outcomes.append((sent(), list(controls)))
        goal = " then ".join(f'press "Section {i}"' for i in range(1, 16))
        task = await self.run_goal([f"ax_press #{i}" for i in range(1, 16)] + ['done "ok"'], outcomes, goal)
        self.assertEqual(task["status"], "dispatched")
        self.assertEqual(len(self.commands), 15)
        self.assertTrue(all(s["state"] == "sent" and not s["done"] for s in task["steps"]))

    async def test_skipped_clause_stays_unproven_despite_lying_reviewer(self):
        task = await self.run_goal(["open Notes", 'done "everything done"', "complete"],
                                   [(verified("Foreground app verified"), [], "com.apple.Notes")],
                                   "Organize the report then open Notes")
        self.assertEqual([s["state"] for s in task["steps"]], ["skipped", "verified"])
        self.assertEqual(task["status"], "unverified")

    def test_hindi_predicates(self):
        from canopy_brain.goal_check import requested_app, requested_input
        steps = task_steps('नोट्स खोलो फिर "शुक्रवार और शनिवार" लिखो और "अगला" दबाओ')
        self.assertEqual(requested_app(steps[0]["request"]), "Notes")
        self.assertEqual(requested_input(steps[1]["request"]), ("edit", "शुक्रवार और शनिवार"))
        self.assertEqual(requested_input(steps[2]["request"]), ("press", "अगला"))

    async def test_spend_cap(self):
        self.s.router.stream_plan = AsyncMock(side_effect=BudgetExceededError("cap"))
        result = await self.s.run_task("Prepare a draft while checking a calculation")
        self.assertIn("spend limit", result["task"]["summary"])
        self.assertFalse(self.commands)

    def test_literal_is_one_step(self):
        steps = task_steps('open Notes then type "Friday and then open Safari"')
        self.assertEqual(len(steps), 2)
        self.assertEqual(steps[-1]["request"], 'type "Friday and then open Safari"')

    async def test_resume_keeps_lower_limit_and_charges_reserved_tokens(self):
        self.s.budget.max_tokens = 10
        saved = await self.pause_after_open()
        self.s.budget.input_tokens = 1
        self.s.router.stream_plan = AsyncMock()
        outcome = await self.s.resume_task(saved, "resume")
        self.assertEqual(outcome["task"]["status"], "blocked")
        self.assertIn("token limit", outcome["task"]["summary"])
        self.assertEqual(self.s.budget.max_tokens, 10)
        self.s.router.stream_plan.assert_not_awaited()
        self.assertFalse(self.commands)

    async def test_resume_keeps_what_live_view_already_used(self):
        live = "openai-realtime"

        def reserve(usd, **limit):
            return self.s.budget.reserve(live, round(usd / 5e-6), 0, model="gpt-realtime-2.1", role="live", **limit)

        self.s.budget.max_usd = 1.0
        self.s.budget.max_tokens = 1_000_000
        self.s.budget.settle(reserve(0.29), 58_000, 0)
        self.s.budget.mark_usage_unknown(reserve(0.20))
        self.s.budget.release(reserve(0.10))
        spent = self.s.budget.spent_usd
        saved = await self.pause_after_open(spent=spent)
        self.assertEqual(self.s.budget.committed_to(live), 0)
        self.s.budget.max_usd = 1.0
        self.s.budget.max_tokens = 1_000_000
        self.outcomes = [(verified("Inspected"), [button(8)], "com.apple.Notes", 42)]
        self.s.router.stream_plan = AsyncMock(side_effect=BudgetExceededError("cap"))
        await self.s.resume_task(saved, "resume")

        budget = self.s.budget
        self.assertAlmostEqual(budget.committed_to(live), 0.49)
        self.assertAlmostEqual(budget.spent_usd + budget.reserved_usd, 0.49)  # Carried once, not charged again.
        with self.assertRaises(BudgetExceededError):
            reserve(0.062288, vendor_limit_usd=0.5)
        reserve(0.005, vendor_limit_usd=0.5)
        # A second pause carries the earlier amount and the new one.
        again = self.s.checkpoint(next(iter(self.s.tasks.values())))[2]
        self.assertAlmostEqual(again.committed_to(live), 0.495)
        self.assertAlmostEqual(again.spent_usd + again.reserved_usd, 0.495)

    async def pause_after_open(self, spent=0.01, goal='open Notes then type "Thursday"'):
        self.s.scope_id = "old"
        self.s.update_elements([], window_id=10)
        self.outcomes = [(verified("Foreground app verified"), [], "com.apple.Notes", 42)]
        ready = asyncio.Event()

        async def plan(**kw):
            if self.commands:
                ready.set()
                await asyncio.Future()
            return "local:fixture", ["open Notes"], 1

        self.s.router.stream_plan = plan
        job = asyncio.create_task(self.s.run_task(goal))
        await asyncio.wait_for(ready.wait(), 1)
        task = next(iter(self.s.tasks.values()))
        self.s.budget.spent_usd = spent
        self.s.budget.input_tokens = 4
        self.s.budget.cache_read_tokens = 2
        self.s.budget.cache_creation_tokens = 1
        self.s.budget.output_tokens = 3
        self.s.budget.reserved_tokens = 2
        self.s.stop_all()
        job.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await job
        saved = self.s.checkpoint(task)
        self.setUp()
        self.s.active_app = "com.apple.Notes"
        self.s.scope_id = "new"
        self.s.scan_status = "complete"
        self.s.update_elements([], window_id=42)
        return saved

    async def test_resume_keeps_the_same_plan_agreement(self):
        specs = [parse_provider_spec("codex-acp:model")]
        self.s.router.select_subscription(specs, managed_billing=True)
        self.s.budget.provider_managed_attempts = 1
        saved = await self.pause_after_open(spent=0)
        self.s.router.select_subscription(specs, managed_billing=True)
        self.outcomes = [(verified("Inspected"), [button(8)], "com.apple.Notes", 42)]
        self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ['say "Check editor"'], 1))
        await self.s.resume_task(saved, "resume")
        report = self.s.budget.report()
        self.assertEqual(report["spent_usd"], 0)
        self.assertEqual(report["cost_basis"], "plan, extra charges possible")
        self.assertEqual(self.s.budget.provider_managed_attempts, 1)
        self.assertEqual(self.s.router.subscription_provider_billing, "codex-acp")

    async def test_resume_cannot_add_consent_or_transfer_it_to_another_company(self):
        for old_consent, new_provider in ((False, "codex-acp"), (True, "antigravity-acp")):
            self.s.router.select_subscription([parse_provider_spec("codex-acp:model")], managed_billing=old_consent)
            saved = await self.pause_after_open(spent=0)
            self.s.router.select_subscription([parse_provider_spec(new_provider + ":model")], managed_billing=True)
            self.s.router.stream_plan = AsyncMock()
            result = await self.s.resume_task(saved, "resume")
            self.assertEqual(result["task"]["status"], "blocked")
            self.s.router.stream_plan.assert_not_awaited()
            self.assertFalse(self.commands)

    async def test_resume_preserves_unknown_cost_and_pending_dollars(self):
        self.s.budget.price_unknown = True
        self.s.budget.provider_managed_attempts = 2
        self.s.budget.reserved_usd = 0.02
        saved = await self.pause_after_open()
        self.s.budget.subscription_plan = True
        self.s.budget.provider_managed_attempts = 1
        self.outcomes = [(verified("Inspected"), [button(8)], "com.apple.Notes", 42)]
        self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ['say "Check editor"'], 1))
        await self.s.resume_task(saved, "resume")
        budget = self.s.budget
        self.assertTrue(budget.price_unknown)
        self.assertEqual(budget.provider_managed_attempts, 3)
        self.assertEqual(budget.report()["cost_basis"], "unknown")
        self.assertEqual(budget.report()["spent_usd"], 0.01)
        self.assertEqual(budget.report()["reserved_usd"], 0.02)
        self.assertEqual(budget.reserved_tokens, 2)
        self.assertEqual(budget.input_tokens, 4)
        with self.assertRaises(BudgetExceededError):
            budget.reserve("openai", 10, 10, model="gpt-6-luna")

    async def test_resume_inspects_before_correcting_remaining_literal(self):
        saved = await self.pause_after_open()
        self.assertFalse(self.commands)
        self.outcomes = [(verified("Inspected"), [button(8)], "com.apple.Notes", 42)]
        self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ['say "Check editor"'], 1))
        outcome = await self.s.resume_task(saved, "actually, use Friday")
        self.assertEqual([c["kind"] for c in self.commands], ["inspect"])
        task = outcome["task"]
        self.assertEqual(task["status"], "handoff", task)
        self.assertEqual(task["text"], 'open Notes then type "Friday"')
        self.assertEqual([step["done"] for step in task["steps"]], [True, False])
        self.assertEqual(self.s.budget.spent_usd, 0.01)
        self.assertEqual(self.s.budget.cache_read_tokens, 2)
        self.assertEqual(self.s.budget.cache_creation_tokens, 1)

    async def test_date_edit_after_app_switch_keeps_goal_and_remaining_work(self):
        goal = 'Please open Notes; type "Thursday" and check the draft.'
        saved = await self.pause_after_open(goal=goal)
        self.outcomes = [(verified("Inspected"), [], "com.apple.Notes", 42)]
        self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ['say "Check editor"'], 1))
        task = (await self.s.resume_task(saved, "Actually, use Friday"))["task"]
        self.assertEqual(task["text"], goal.replace("Thursday", "Friday"))
        self.assertEqual([s["done"] for s in task["steps"]], [True, False, False])
        self.assertEqual([c["kind"] for c in self.commands], ["inspect"])

    async def test_new_request_after_correction_starts_without_prior_progress(self):
        saved = await self.pause_after_open()
        self.outcomes = [(verified("Inspected"), [], "com.apple.Notes", 42)]
        self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ['say "Check editor"'], 1))
        corrected = (await self.s.resume_task(saved, "Actually, use Friday"))["task"]
        self.assertEqual(corrected["text"], 'open Notes then type "Friday"')
        fresh = (await self.s.run_task("Check the spelling of this heading"))["task"]
        self.assertNotEqual(fresh["task_id"], corrected["task_id"])
        record = self.s.tasks[fresh["task_id"]]
        self.assertFalse(record.verified_prefix or record.redirected or record.resumed)
        self.assertEqual([s["request"] for s in record.steps], ["Check the spelling of this heading"])

    async def test_different_window_cannot_resume(self):
        saved = await self.pause_after_open()
        self.s.update_elements([], window_id=43)
        self.assertEqual((await self.s.resume_task(saved, "resume"))["task"]["status"], "blocked")
        self.assertFalse(self.commands)

    async def test_slow_app_refreshes_without_repeating_input(self):
        task = await self.run_goal(["wait 50", "ax_press #8", 'done "ok"'],
                                   [(verified("Inspected"), [button(8)]), (sent(), [button(9)])])
        self.assertEqual([c["kind"] for c in self.commands], ["inspect", "ax_press"])
        self.assertEqual(task["status"], "dispatched")
        self.assertFalse(next(iter(self.s.tasks.values())).resumable)


class ResumeConnection(ReviewFixture):
    options = dict(mode="drive", drive_consent=True, confirmations=True, revoked_tasks=[],
                   capabilities=["task.started", "capture.invalidation", "act.general.v1", "task.progress"])

    async def test_disconnect_then_explicit_one_use_resume(self):
        await self.exercise_one_use_resume()

    async def test_spoken_takeover_changed_window_never_replans(self):
        await self.exercise_one_use_resume(reject="window")

    async def test_spoken_takeover_preserves_user_edits(self):
        await self.exercise_one_use_resume(reject="edit")

    async def test_spoken_takeover_missing_object_is_not_a_match(self):
        await self.exercise_one_use_resume(reject="missing")

    async def test_spoken_takeover_never_confirms_a_review(self):
        await self.exercise_one_use_resume(reject="review")

    async def exercise_one_use_resume(self, receive_wire=None, *, reject=None):
        from canopy_brain.protocol import make_owner_proof
        target = dict(active_app="com.apple.TextEdit", elements=[] if reject == "missing" else [self.field], window_id=41,
                      scope_id="11111111-1111-1111-1111-111111111111", scan_status="complete")
        self.post("ax.elements", **target)

        async def pending(**kw):
            await asyncio.Future()

        self.session.router.stream_plan = pending
        self.post("input.text.append", text="Prepare a draft and check the date")
        await self.read("task.started")
        token = (await self.read("task.progress")).data["id"]
        await self.close()
        self.assertIn(token, self.server.paused)
        self.sid = None
        self.handle = asyncio.create_task(self.server.handle_connection(self))
        self.post("session.create", owner_nonce="next", owner_proof=make_owner_proof(self.owner_token, "next"),
                  **self.options)
        self.sid = (await self.read("session.created")).session
        self.session = self.server.sessions[self.sid]
        self.session.router.stream_plan = AsyncMock(return_value=("local:fixture", ['say "Check the app"'], 1))
        target["scope_id"] = "22222222-2222-2222-2222-222222222222"
        if reject == "window":
            target["window_id"] += 1
        if reject == "edit":
            target["elements"] = [dict(self.field, value="My updated text")]
        self.post("ax.elements", **target)
        if reject:
            self.post("task.resume", resume_id=token, text="resume", spoken_takeover=True, confirmed=reject == "review")
            await self.read("task.started")
            await self.status("blocked")
            self.session.router.stream_plan.assert_not_awaited()
            return
        if receive_wire is None:
            self.post("task.resume", resume_id=token, text="resume")
        else:
            self.incoming.put_nowait(receive_wire(token, self.sid))
        await self.read("task.started")
        self.assertNotIn(token, self.server.paused)
        action = (await self.read("action.execute")).data
        self.assertEqual(action["kind"], "inspect")
        self.post("ax.elements", cmd_id=action["cmd_id"], **target)
        self.post("action.result", cmd_id=action["cmd_id"], **verified("Inspected"))
        await self.read("task.progress")
        await self.status("handoff")
        await self.read("budget.update")
        self.post("task.resume", resume_id=token, text="resume")
        await self.read("task.started")
        await self.status("blocked")
