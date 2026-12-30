"""Synthetic local owner snapshots and exact user excerpts. No runtime wiring."""
from dataclasses import replace
import json
import unittest

from canopy_brain.commands import parse_command
from canopy_brain.goal_check import task_steps
from canopy_brain.task_correction import Correction, Decision, Edit, Intent, Outstanding, reconcile, revise_pending_date
from canopy_brain.task_plan import ConstraintKind as Kind, Obstacle, TaskPlan


def graph(goal, bounds, steps):
    return TaskPlan.parse(goal, json.dumps([bounds, steps], ensure_ascii=False))


class CorrectionTests(unittest.TestCase):
    def setUp(self):
        self.plan = graph(
            "Open Preview, keep the image, use dark background, title at top, export without sharing",
            [["preference", "dark"], ["preference", "top"], ["restriction", "without sharing"]],
            [["app", "Preview", []], ["control", "keep the image", [1]],
             ["control", "dark background", [1]], ["text", "title at top", [2]],
             ["control", "export", [3, 4]]])
        self.receipts = [dict(action="open", activated="Preview", evidence="Foreground app verified")]
        self.plan = self.plan.observe(1, self.receipts, cmd_id="first")
        self.change = Correction("task", 1, "Actually, keep the original background and title at bottom",
                                 (Edit(Kind.PREFERENCE, "dark", "original"),
                                  Edit(Kind.PREFERENCE, "top", "bottom")))

    def advise(self, request, plan=None, outstanding=(), receipt_count=None):
        if receipt_count is None:
            receipt_count = 1 if plan is None else len(plan.results)
        return reconcile("task", plan or self.plan, request,
                         outstanding=outstanding, receipt_count=receipt_count)

    def test_date_correction_only_changes_a_unique_pending_day(self):
        goal = 'type "Friday" then type "Friday"'
        steps = task_steps(goal)
        self.assertIsNone(revise_pending_date(goal, steps, 0, "Sunday"))
        steps[0].update(done=True, state="verified")
        self.assertEqual(revise_pending_date(goal, steps, 1, "Sunday"),
                         'type "Friday" then type "Sunday"')
        self.assertIsNone(revise_pending_date(goal, steps, 0, "Sunday"))
        steps[1]["request"] = 'type "Thursday"'
        self.assertIsNone(revise_pending_date(goal, steps, 1, "Sunday"))

    def test_atomic_edits_preserve_unrelated_goal_proof_and_dependencies(self):
        advice = self.advise(self.change)
        self.assertEqual(advice.decision, Decision.RECHECK)
        self.assertEqual(advice.affected, (3, 4, 5))
        new = advice.proposal
        self.assertEqual(new.goal, "Open Preview, keep the image, use original background, title at bottom, export without sharing")
        self.assertEqual(new.constraints, (("preference", "original"), ("preference", "bottom"),
                                           ("restriction", "without sharing")))
        self.assertEqual(new.steps[1], self.plan.steps[1])
        self.assertEqual(new.steps[4].needs, (3, 4))
        self.assertEqual(new.results, self.plan.results)
        self.assertEqual((new.results[0].cmd_id, new.results[0].plan_revision), ("first", 1))
        self.assertEqual(new.plan_revision, 2)
        self.assertTrue(advice.invalidate_approvals and advice.purge_references)
        self.assertEqual(self.advise(self.change, new).decision, Decision.STALE)
        self.assertIn("dark", self.plan.goal)

    def test_multilingual_revisions_do_not_require_application_templates(self):
        for goal, text, old, new, kind in [
            ("कल ऊपर शीर्षक रखो", "नहीं, इसे थोड़ा नीचे करो।", "ऊपर", "थोड़ा नीचे", Kind.PREFERENCE),
            ("Report Jaipur ko bhejo", "Nahi, Pune ko bhejo", "Jaipur", "Pune", Kind.DESTINATION),
            ("Keep ३ examples", "Actually keep ५", "३", "५", Kind.QUANTITY),
            ("Compare on Friday", "Instead use Monday", "Friday", "Monday", Kind.DATE),
        ]:
            with self.subTest(goal=goal):
                plan = graph(goal, [[kind, old]], [["control", goal, []]])
                result = self.advise(Correction("task", 1, text, (Edit(kind, old, new),)), plan)
                self.assertEqual(result.proposal.goal, goal.replace(old, new))
                self.assertEqual(result.proposal.steps[0].objective, result.proposal.goal)
                self.assertEqual(result.proposal.constraints, ((kind, new),))

    def test_stale_task_or_revision_cannot_edit_newer_plan(self):
        for change in [replace(self.change, task_id="other"), replace(self.change, plan_revision=True),
                       replace(self.change, plan_revision=2)]:
            stale = self.advise(change)
            self.assertEqual(stale.decision, Decision.STALE)
            self.assertFalse(stale.invalidate_approvals or stale.purge_references)

    def test_ambiguity_and_missing_grounding_reject_entire_patch(self):
        first, second = self.change.edits
        for change in [replace(self.change, text="That's the wrong person", edits=()),
                       replace(self.change, edits=(first, first)), replace(self.change, text="original only"),
                       replace(self.change, edits=(first, replace(second, kind=Kind.DATE))),
                       replace(self.change, edits=(first, replace(second, new="original"))),
                       replace(self.change, text="original bottom bottom")]:
            advice = self.advise(change)
            self.assertEqual(advice.decision, Decision.CLARIFY)
            self.assertIsNone(advice.proposal)
        for goal, objective in [("dark then dark", "dark"), ("dark background", "background"),
                                ("darker", "darker")]:
            plan = graph(goal, [["preference", "dark"]], [["control", objective, []]])
            request = replace(self.change, edits=(first,))
            self.assertEqual(self.advise(request, plan).decision, Decision.CLARIFY)

    def test_completed_work_requires_inspection_without_automatic_undo(self):
        row = dict(action="click", evidence="AX button pressed")
        done = self.plan.observe(3, self.receipts + [row], "dark background", cmd_id="paint")
        decision = self.advise(self.change, done)
        self.assertEqual(decision.decision, Decision.INSPECT)
        self.assertIsNone(decision.proposal)
        undo = Correction("task", 1, "Undo the last two changes", intent=Intent.UNDO)
        self.assertEqual(self.advise(undo, done).decision, Decision.UNSUPPORTED)

    def test_pending_or_delayed_effect_never_authorizes_replay(self):
        for pending in [Outstanding("paint", 3, 1), Outstanding("old", 3, 0), Outstanding("first", 1, 1)]:
            advice = self.advise(self.change, outstanding=(pending,))
            self.assertEqual(advice.decision, Decision.RECONCILE)
            self.assertEqual(advice.outstanding, (pending,))
            self.assertIsNone(advice.proposal)
        sent = self.plan.mark_sent(3)
        for intent in (Intent.EDIT, Intent.CONTINUE, Intent.UNDO):
            advice = self.advise(replace(self.change, intent=intent), sent)
            self.assertEqual(advice.decision, Decision.RECONCILE)
            self.assertIsNone(advice.proposal)
        self.assertNotIn(3, sent.ready)
        self.assertNotIn(5, sent.ready)

    def test_stop_pause_and_continue_cannot_reuse_approvals(self):
        for intent, expected in [(Intent.STOP, Decision.STOP), (Intent.PAUSE, Decision.PAUSE)]:
            result = self.advise(Correction("task", 1, intent.value, intent=intent),
                                 outstanding=(Outstanding("live", 3, 1),))
            self.assertEqual(result.decision, expected)
            self.assertIsNone(result.proposal)
            self.assertTrue(result.invalidate_approvals)
        result = self.advise(Correction("task", 1, "Continue from there", intent=Intent.CONTINUE))
        self.assertEqual(result.decision, Decision.RECHECK)
        self.assertEqual(result.proposal.goal, self.plan.goal)
        self.assertIs(result.proposal, self.plan)
        self.assertTrue(result.invalidate_approvals)
        self.assertFalse(result.purge_references)

    def test_late_verified_effect_requires_owner_reconciliation_then_inspection(self):
        pending = (Outstanding("paint", 3, 1),)
        row = dict(action="click", evidence="AX button pressed")
        observed = self.plan.observe(3, self.receipts + [row], "dark background", cmd_id="paint")
        self.assertEqual(self.advise(self.change, observed, pending).decision, Decision.RECONCILE)
        self.assertEqual(self.advise(self.change, observed, ()).decision, Decision.INSPECT)
        self.assertEqual(self.advise(self.change, self.plan, ()).decision, Decision.RECHECK)

    def test_overlap_or_partial_hindi_word_needs_clarification(self):
        plan = graph("dark background", [["preference", "dark"], ["condition", "dark background"]],
                     [["control", "dark background", []]])
        request = Correction("task", 1, "blue foreground", (Edit(Kind.PREFERENCE, "dark", "blue"),
                                                          Edit(Kind.CONDITION, "dark background", "foreground")))
        self.assertEqual(self.advise(request, plan).decision, Decision.CLARIFY)
        plan = graph("नीला रंग", [["preference", "नील"]], [["control", "नीला रंग", []]])
        request = Correction("task", 1, "लाल रंग", (Edit(Kind.PREFERENCE, "नील", "लाल"),))
        self.assertEqual(self.advise(request, plan).decision, Decision.CLARIFY)

    def test_only_receipt_prefix_survives_revised_projection(self):
        plan = graph("Open TextEdit then Finder then inspect and maximize",
                     [["destination", "Finder"]],
                     [["app", "TextEdit", []], ["app", "Finder", [1]],
                      ["observation", "inspect", [2]], ["window", "maximize", [3]]])
        first = (1, "first", parse_command("open TextEdit"))
        speculative = plan.project([first, (2, "old", parse_command("open Finder"))])
        row = dict(action="open", activated="TextEdit", evidence="Foreground app verified")
        plan = plan.observe(1, [row], cmd_id="first")
        prefix = plan.project([first])
        request = Correction("task", 1, "Preview instead", (Edit(Kind.DESTINATION, "Finder", "Preview"),))
        result = self.advise(request, plan)
        self.assertEqual(result.affected, (2, 3, 4))
        revised = result.proposal
        self.assertEqual(revised.ready, (2,))
        self.assertIsNone(revised.project([], prefix=speculative))
        projection = revised.project([(2, "fresh", parse_command("open Preview"))], prefix=prefix)
        self.assertEqual([(s.cmd_id, s.plan_revision, s.receipt) for s in projection],
                         [("first", 1, 1), ("fresh", 2, None)])
        self.assertEqual(projection[1].depends_on, ("first",))

    def test_ambiguous_ownership_and_replacement_collisions(self):
        for goal, bounds, objectives in [
            ("dark background", [], ["dark", "dark background"]),
            ("dark background", [["restriction", "dark background"]], ["dark background"]),
            ("dark and original", [], ["dark", "original"]),
            ("dark background", [], ["dark background", "dark background"]),
            ("dark background", [], ["dark back", "ark background"]),
        ]:
            with self.subTest(goal=goal, objectives=objectives):
                plan = graph(goal, [["preference", "dark"], *bounds],
                             [["control", obj, []] for obj in objectives])
                request = replace(self.change, edits=self.change.edits[:1])
                self.assertEqual(self.advise(request, plan).decision, Decision.CLARIFY)

    def test_correction_does_not_clear_recovery_obstacles(self):
        for obstacle in Obstacle:
            plan = replace(self.plan, obstacle=obstacle)
            self.assertEqual(self.advise(self.change, plan).proposal.obstacle, obstacle)

    def test_unbound_and_sent_effects_survive_interruptions(self):
        pending = (Outstanding("unbound", None, None),)
        plan = self.plan.mark_sent(2)
        for text, intent, expected in [
            ("Stop", Intent.STOP, Decision.STOP), ("रुको", Intent.STOP, Decision.STOP),
            ("ruk jao", Intent.STOP, Decision.STOP), ("pause", Intent.PAUSE, Decision.PAUSE),
            ("continue", Intent.CONTINUE, Decision.RECONCILE),
        ]:
            result = self.advise(Correction("task", 1, text, intent=intent), plan, pending)
            self.assertEqual(result.decision, expected)
            self.assertEqual(result.sent, (2,))
            self.assertEqual(result.outstanding, pending)
            self.assertIsNone(result.proposal)
            self.assertTrue(result.invalidate_approvals)
            self.assertEqual(result.purge_references, intent == Intent.STOP)
            self.assertEqual(result.suspend_references, intent != Intent.STOP)

    def test_joiner_cannot_split_hindi_word(self):
        for joiner in ("\u200c", "\u200d"):
            goal = f"क्{joiner}ष"
            plan = graph(goal, [["preference", "ष"]], [["text", goal, []]])
            request = Correction("task", 1, "लाल", (Edit(Kind.PREFERENCE, "ष", "लाल"),))
            self.assertEqual(self.advise(request, plan).decision, Decision.CLARIFY)

    def test_off_plan_work_requires_inspection_even_after_settlement(self):
        pending = (Outstanding("mail", None, None),)
        gap = replace(self.plan, results=(replace(self.plan.results[0], receipt=2),))
        for request in (self.change, Correction("task", 1, "continue", intent=Intent.CONTINUE)):
            self.assertEqual(self.advise(request, outstanding=pending, receipt_count=2).decision,
                             Decision.RECONCILE)
            for plan, count in [(self.plan, 2), (gap, 1), (gap, 2), (self.plan, True)]:
                advice = self.advise(request, plan, receipt_count=count)
                self.assertEqual(advice.decision, Decision.INSPECT)
                self.assertIsNone(advice.proposal)
                self.assertTrue(advice.invalidate_approvals)
                self.assertEqual(advice.purge_references, request.intent == Intent.EDIT)
                self.assertEqual(advice.suspend_references, request.intent == Intent.CONTINUE)
        with self.assertRaises(TypeError):
            reconcile("task", self.plan, self.change, outstanding=())

    def test_compact_plan_at_byte_limit_can_be_corrected(self):
        def payload(a, b):
            return json.dumps([[["preference", "dark"]], [["control", "dark", []],
                               ["text", a, [1]], ["text", b, [2]]]], separators=(",", ":"))

        a = "a" * 130
        b = "b" * (320 - len(payload(a, "")))
        goal = f"dark {a} {b}"
        plan = TaskPlan.parse(goal, payload(a, b))
        request = Correction("task", 1, "make it blue", (Edit(Kind.PREFERENCE, "dark", "blue"),))
        self.assertEqual(self.advise(request, plan).proposal.goal, f"blue {a} {b}")
        oversized = replace(request, text="green", edits=(Edit(Kind.PREFERENCE, "dark", "green"),))
        self.assertEqual(self.advise(oversized, plan).decision, Decision.CLARIFY)

    def test_wait_then_ambiguous_window_change_purges_dormant_references(self):
        wait = self.advise(Correction("task", 1, "Wait", intent=Intent.PAUSE))
        self.assertEqual(wait.decision, Decision.PAUSE)
        self.assertFalse(wait.purge_references)
        self.assertTrue(wait.invalidate_approvals)
        change = self.advise(Correction("task", 1, "Use the other window"))
        self.assertEqual(change.decision, Decision.CLARIFY)
        self.assertTrue(change.purge_references)
        self.assertIsNone(change.proposal)

    def test_hindi_byte_limit_counts_utf8_after_relative_change(self):
        def payload(padding):
            return json.dumps([[["preference", "नीचे"]], [["text", "नीचे", []],
                               ["text", padding, [1]]]], ensure_ascii=False, separators=(",", ":"))

        padding = "क" * 80
        padding += "x" * (319 - len(payload(padding).encode()))
        self.assertEqual(len(payload(padding).encode()), 319)
        plan = TaskPlan.parse(f"नीचे {padding}", payload(padding))
        request = Correction("task", 1, "नहीं, इसे थोड़ा ऊपर करो।",
                             (Edit(Kind.PREFERENCE, "नीचे", "ऊपर"),))
        self.assertEqual(self.advise(request, plan).proposal.goal, f"ऊपर {padding}")
        longer = replace(request, edits=(Edit(Kind.PREFERENCE, "नीचे", "थोड़ा ऊपर"),))
        self.assertEqual(self.advise(longer, plan).decision, Decision.CLARIFY)

    def test_quantity_requires_whole_number_in_goal_and_correction(self):
        for number, fragment in [("3.5", "3"), ("3,500", "500"), ("३.५", "५"),
                                 ("3\u202f500", "3"), ("٣٫٥", "٣"), ("-3", "3")]:
            with self.subTest(number=number):
                for goal, old, text, new in [(number, fragment, "8", "8"),
                                             ("8", "8", number, fragment)]:
                    plan = graph(goal, [["quantity", old]], [["text", goal, []]])
                    request = Correction("task", 1, text, (Edit(Kind.QUANTITY, old, new),))
                    self.assertEqual(self.advise(request, plan).decision, Decision.CLARIFY)
        plan = graph("Keep 3.5 liters", [["quantity", "3.5"]], [["text", "Keep 3.5 liters", []]])
        change = Correction("task", 1, "Keep 5.", (Edit(Kind.QUANTITY, "3.5", "5"),))
        self.assertEqual(self.advise(change, plan).proposal.goal, "Keep 5 liters")

    def test_escaped_separators_in_untouched_objective_survive(self):
        for separator in ("\u0085", "\u2028", "\u2029"):
            objective = f"First{separator}Second"
            payload = json.dumps([[["preference", "dark"]],
                                  [["text", objective, []], ["control", "dark", []]]])
            plan = TaskPlan.parse(f"{objective} dark", payload)
            change = replace(self.change, edits=self.change.edits[:1])
            revised = self.advise(change, plan).proposal
            self.assertEqual(revised.steps[0], plan.steps[0])
            self.assertEqual(revised.goal, f"{objective} original")

    def test_adjacent_edits_affect_owner_even_when_objective_is_identical(self):
        plan = graph("Use dark-blue then export", [["preference", "dark"], ["preference", "-blue"]],
                     [["control", "Use dark-blue", []], ["control", "export", [1]]])
        change = Correction("task", 1, "Use dark-blue",
                            (Edit(Kind.PREFERENCE, "dark", "dark-"),
                             Edit(Kind.PREFERENCE, "-blue", "blue")))
        pending = self.advise(change, plan)
        self.assertEqual(pending.affected, (1, 2))
        self.assertEqual(pending.proposal.steps, plan.steps)
        self.assertNotEqual(pending.proposal.constraints, plan.constraints)
        self.assertTrue(pending.purge_references)
        done = plan.observe(1, [dict(action="click", evidence="AX button pressed")],
                            "Use dark-blue", cmd_id="paint")
        completed = self.advise(change, done)
        self.assertEqual(completed.affected, (1, 2))
        self.assertEqual(completed.decision, Decision.INSPECT)
        self.assertIsNone(completed.proposal)

    def test_numeric_excerpts_cover_entire_quantity_or_date(self):
        for kind, token, fragment in [
            (Kind.QUANTITY, "3/4", "3"), (Kind.QUANTITY, "3/4", "4"),
            (Kind.QUANTITY, "3⁄4", "3"), (Kind.QUANTITY, "3 ½", "½"),
            (Kind.QUANTITY, "3 ½", "3"), (Kind.QUANTITY, "3½", "3"),
            (Kind.QUANTITY, "3.5", ".5"), (Kind.QUANTITY, "3.5", "3."),
            (Kind.QUANTITY, "3,500", ",500"), (Kind.QUANTITY, "3 500", "500"),
            (Kind.QUANTITY, "३/४", "३"), (Kind.QUANTITY, "3-5", "3"),
            (Kind.QUANTITY, "3–5", "5"), (Kind.QUANTITY, "3 – 5", "3"),
            (Kind.QUANTITY, "3\u00a0/\u00a04", "3"), (Kind.QUANTITY, "3\u2009⁄\u20094", "4"),
            (Kind.QUANTITY, "3\u202f–\u202f5", "3"), (Kind.QUANTITY, "3\u2009–\u20095", "5"),
            (Kind.QUANTITY, "3\u00a0–\u00a05", "3"), (Kind.DATE, "10\u202f:\u00a030", "30"),
            (Kind.DATE, "10:30", "10"), (Kind.DATE, "10:30", ":30"),
            (Kind.DATE, "2026-12-31", "12"), (Kind.DATE, "३/४", "४"),
        ]:
            with self.subTest(token=token, fragment=fragment):
                for source, old, target, new in [(token, fragment, "8", "8"),
                                                  ("8", "8", token, fragment),
                                                  ("8", "8", token, token),
                                                  (token, token, "8", "8")]:
                    goal = f"Use {source}"
                    plan = graph(goal, [[kind, old]], [["text", goal, []]])
                    request = Correction("task", 1, f"Use {target}.", (Edit(kind, old, new),))
                    result = self.advise(request, plan)
                    if old == source and new == target:
                        self.assertEqual(result.proposal.goal, f"Use {target}")
                    else:
                        self.assertEqual(result.decision, Decision.CLARIFY)
                        self.assertIsNone(result.proposal)

    def test_same_goal_rebinding_invalidates_owner_and_completed_descendant(self):
        goal = "use red dark blue now"
        plan = graph(goal, [["preference", "red"], ["preference", "dark blue"]],
                     [["control", "use red dark blue", []], ["control", "now", [1]]])
        request = Correction("task", 1, "red dark, blue",
                             (Edit(Kind.PREFERENCE, "red", "red dark"),
                              Edit(Kind.PREFERENCE, "dark blue", "blue")))
        result = self.advise(request, plan)
        self.assertEqual(result.affected, (1, 2))
        self.assertTrue(result.purge_references)
        self.assertEqual((result.proposal.goal, result.proposal.steps), (plan.goal, plan.steps))
        receipts = []
        for index, step in enumerate(plan.steps, 1):
            receipts.append(dict(action="click", evidence="AX button pressed"))
            plan = plan.observe(index, receipts, step.objective, cmd_id=f"done{index}")
        self.assertEqual(len(plan.results), 2)
        completed = self.advise(request, plan)
        self.assertEqual(completed.decision, Decision.INSPECT)
        self.assertEqual(completed.affected, (1, 2))
        self.assertTrue(completed.purge_references)
        self.assertIsNone(completed.proposal)

    def test_quarter_cup_cannot_be_edited_by_numerator_alone(self):
        for goal, old, text, new in [
            ("Use 1/4 cup", "1", "Use 2 cups", "2"),
            ("Use 2 cups", "2", "Use 1/4 cup", "1"),
        ]:
            plan = graph(goal, [["quantity", old]], [["text", goal, []]])
            request = Correction("task", 1, text, (Edit(Kind.QUANTITY, old, new),))
            result = self.advise(request, plan)
            self.assertEqual(result.decision, Decision.CLARIFY)
            self.assertIsNone(result.proposal)

    def test_horizontal_numeric_spacing_keeps_both_endpoints_bound(self):
        spaces = ("\t", " ", "\u00a0", "\u1680", *map(chr, range(0x2000, 0x200c)),
                  "\u202f", "\u205f", "\u2060", "\u3000")
        for space in spaces:
            for sep in ("/", "-", "–", ":", ""):
                kind = Kind.DATE if sep == ":" else Kind.QUANTITY
                last = "4" if sep else "500"
                token = f"3{space}{sep}{space}{last}" if sep else f"3{space}{last}"
                with self.subTest(space=ascii(space), separator=sep):
                    for excerpt in ("3", last, token):
                        for goal, old, text, new in [(token, excerpt, "8", "8"),
                                                     ("8", "8", token, excerpt)]:
                            plan = graph(goal, [[kind, old]], [["text", goal, []]])
                            change = Correction("task", 1, text, (Edit(kind, old, new),))
                            advice = self.advise(change, plan)
                            if excerpt == token:
                                self.assertEqual(advice.proposal.goal, text)
                            else:
                                self.assertEqual(advice.decision, Decision.CLARIFY)
                                self.assertIsNone(advice.proposal)

    def test_separate_numbers_and_line_breaks_do_not_form_numeric_spans(self):
        breaks = ("\r\n", "\n", "\r", "\v", "\f", "\x1c", "\x1d", "\x1e",
                  "\x85", "\u2028", "\u2029")
        for gap in (*breaks, " and ", ", ", " cups and ", "\t/\n", "\r–\u2007"):
            with self.subTest(gap=ascii(gap)):
                goal = f"3{gap}500"
                # Encode the line breaks as JSON escapes on the wire.
                plan = TaskPlan.parse(goal, json.dumps([[["quantity", "3"]], [["text", goal, []]]]))
                change = Correction("task", 1, f"8{gap}500", (Edit(Kind.QUANTITY, "3", "8"),))
                revised = self.advise(change, plan).proposal
                self.assertEqual(revised.goal, change.text)
                self.assertEqual(revised.steps[0].objective, change.text)

    def test_long_horizontal_runs_preserve_numeric_boundaries(self):
        plan = graph("8", [["quantity", "8"]], [["text", "8", []]])
        gap = "\u2007\t\u200b\u2060" * 5000
        change = Correction("task", 1, f"3{gap}/4", (Edit(Kind.QUANTITY, "8", "3"),))
        self.assertEqual(self.advise(change, plan).decision, Decision.CLARIFY)
        separate = replace(change, text=f"3{gap}\n4")
        self.assertEqual(self.advise(separate, plan).proposal.goal, "3")
