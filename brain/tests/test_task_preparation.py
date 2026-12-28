"""Offline synthetic fixtures. Run directly with --timing for an illustrative comparison."""

from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace
import gc
from statistics import median
import sys
from threading import Event
from time import perf_counter, sleep
import unittest
from unittest.mock import patch
from weakref import ref

from canopy_brain import task_preparation as prep
from canopy_brain.capability_registry import Fact, Risk, describe
from canopy_brain.task_plan import Obstacle, TaskPlan

PAYLOAD = ('[[["restriction","synthetic-private"]],'
           '[["app","alpha",[]],["document","beta",[1]],["observation","gamma",[1]],'
           '["text","delta",[2,3]],["app","omega",[]]]]')
CONTEXT = dict(scope=1, provider=2)


def fixture():
    return TaskPlan.parse("synthetic-private alpha beta gamma delta omega", PAYLOAD)


class PreparationTests(unittest.TestCase):
    def setUp(self):
        self.plan = fixture()
        self.owner = prep.Preparation()
        self.ticket = self.owner.begin(self.plan, 1, **CONTEXT)

    def take(self):
        return self.owner.take(self.ticket, self.plan, **CONTEXT)

    def test_contracts_only_no_progress_or_replay(self):
        self.owner.prepare(self.ticket)
        hints = self.take()
        self.assertEqual(hints, (
            prep.Hint(2, (describe("new_document"),)),
            prep.Hint(3, (describe("inspect"), describe("verify"))),
        ))
        document, = hints[0].candidates
        self.assertEqual((document.requires, document.risk, document.verification),
                         ((Fact.ACTIVE,), Risk.EDIT, "blank_document"))
        self.assertEqual(self.plan, fixture())
        self.assertEqual(self.plan.ready, (1, 5))
        self.owner.prepare(self.ticket)
        self.assertEqual(self.take(), ())

    def test_no_goal_retention_even_during_work(self):
        weak = ref(self.plan)
        del self.plan
        gc.collect()
        self.assertIsNone(weak())
        self.owner.prepare(self.ticket)
        for excerpt in fixture().goal.split():
            self.assertNotIn(excerpt, repr((self.ticket, vars(self.owner))))
        self.assertEqual(self.owner.take(self.ticket, fixture(), **CONTEXT), ())

    def test_free_text_cannot_enter_worker_ticket(self):
        first, second, *rest = self.plan.steps
        malformed = replace(self.plan, steps=(first, replace(second, output=self.plan.goal), *rest))
        self.assertIsNone(self.owner.begin(malformed, 1, **CONTEXT))
        self.assertEqual(self.take(), ())

    def test_unready_sent_blocked_or_no_children(self):
        for plan, current in [(self.plan, 2), (self.plan, 5), (self.plan, True),
                              (self.plan.mark_sent(5), 1),
                              (replace(self.plan, obstacle=Obstacle.REVIEW), 1)]:
            self.assertIsNone(self.owner.begin(plan, current, **CONTEXT))

    def test_join_requires_other_receipt(self):
        plan = self.plan.observe(1, [dict(action="open", activated="alpha",
                                         evidence="Foreground app verified")])
        self.assertIsNone(self.owner.begin(plan, 2, **CONTEXT))
        plan = plan.observe(3, [{}, dict(action="inspect", evidence="synthetic",
                                         evidence_source="ax_readback")], "gamma")
        ticket = self.owner.begin(plan, 2, **CONTEXT)
        self.owner.prepare(ticket)
        hint, = self.owner.take(ticket, plan, **CONTEXT)
        self.assertEqual(hint, prep.Hint(4, (describe("type"), describe("ax_set"))))

    def test_context_mismatch_discards_even_if_restored(self):
        for plan, scope, provider in [(fixture(), 1, 2), (self.plan.revise(PAYLOAD), 1, 2),
                                      (self.plan.mark_sent(1), 1, 2),
                                      (self.plan, 2, 2), (self.plan, 1, 3)]:
            ticket = self.owner.begin(self.plan, 1, **CONTEXT)
            self.owner.prepare(ticket)
            self.assertEqual(self.owner.take(ticket, plan, scope=scope, provider=provider), ())
            self.assertEqual(self.owner.take(ticket, self.plan, **CONTEXT), ())

    def test_invalidation_after_publication(self):
        for change in prep.Change:
            with self.subTest(change=change):
                owner = prep.Preparation()
                ticket = owner.begin(self.plan, 1, **CONTEXT)
                owner.prepare(ticket)
                owner.invalidate(change)
                if change in (prep.Change.STOP, prep.Change.WAIT):
                    self.assertIsNone(owner.begin(self.plan, 1, **CONTEXT))
                owner.resume()
                self.assertEqual(owner.take(ticket, self.plan, **CONTEXT), ())
                fresh = owner.begin(self.plan, 1, **CONTEXT)
                self.assertEqual(fresh is None, change is prep.Change.STOP)

    def test_late_publication_after_invalidation_or_replacement(self):
        for change in (*prep.Change, None):
            with self.subTest(change=change), ThreadPoolExecutor(1) as pool:
                owner = prep.Preparation()
                old = owner.begin(self.plan, 1, **CONTEXT)
                started, release = Event(), Event()

                def delayed():
                    started.set()
                    self.assertTrue(release.wait(3))
                    return ()

                with patch.object(prep, "discover", delayed):
                    work = pool.submit(owner.prepare, old)
                    self.assertTrue(started.wait(3))
                    if change:
                        owner.invalidate(change)
                    owner.resume()
                    new = owner.begin(self.plan, 1, **CONTEXT)
                if new:
                    owner.prepare(new)
                release.set()
                work.result(timeout=3)
                self.assertEqual(owner.take(old, self.plan, **CONTEXT), ())
                if new:
                    self.assertTrue(owner.take(new, self.plan, **CONTEXT)[0].candidates)

    def test_early_read_closes_request(self):
        self.assertEqual(self.take(), ())
        self.owner.prepare(self.ticket)
        self.assertEqual(self.take(), ())


def timing():
    """Same two artificial waits and real metadata lookup in both arms."""
    discover = prep.discover

    def delayed_lookup():
        sleep(0.010)
        return discover()

    samples = {False: [], True: []}
    plan = fixture()
    with ThreadPoolExecutor(1) as pool, patch.object(prep, "discover", delayed_lookup):
        for pair in range(12):
            for overlap in (bool(pair % 2), not bool(pair % 2)):
                owner = prep.Preparation()
                start = perf_counter()
                ticket = owner.begin(plan, 1, **CONTEXT)
                if overlap:
                    work = pool.submit(owner.prepare, ticket)
                    sleep(0.015)
                    work.result()
                else:
                    sleep(0.015)
                    owner.prepare(ticket)
                hints = owner.take(ticket, plan, **CONTEXT)
                samples[overlap].append(1000 * (perf_counter() - start))
                if pair == 0 and not overlap:
                    control = hints
                if not hints or hints != control:
                    raise AssertionError("missing or unequal hints")
    for overlap, values in samples.items():
        print(f"synthetic {overlap=} n={len(values)} median={median(values):.2f} ms")


if __name__ == "__main__":
    if sys.argv[1:] == ["--timing"]:
        timing()
    else:
        unittest.main()
