"""Synthetic semantic fixtures only."""

from datetime import date, datetime
from unittest import TestCase
from unittest.mock import patch

from canopy_brain.procedure_proposal import (
    Action, Chart, Consent, Event, InvalidProposal, Permissions, Slot, propose,
)


def demo(consent, day, chart):
    return (
        Event(consent, Action.DASHBOARD),
        Event(consent, Action.WEEK, date(2026, 1, day)),
        Event(consent, Action.CSV),
        Event(consent, Action.NUMBERS),
        Event(consent, Action.CHART, chart),
        Event(consent, Action.PDF),
    )


PARAMS = dict(week_start=date(2026, 1, 19), chart=Chart.LINE)
GRANTS = dict(dashboard=True, numbers=True, export=True)


class ProcedureTests(TestCase):
    def setUp(self):
        self.consent = Consent(authorized=True)
        self.first = demo(self.consent, 5, Chart.BAR)
        self.second = demo(self.consent, 12, Chart.LINE)
        self.proposal = propose((self.first, self.second), self.consent)
        self.permissions = Permissions(**GRANTS)

    def begin(self):
        self.proposal.approve(self.proposal.review)
        token = self.proposal.begin_validation(**PARAMS)
        return token, self.permissions.check(token)

    def test_pattern_and_advisory_result(self):
        review = self.proposal.review
        self.assertEqual(review.slots, (Slot("week_start", date), Slot("chart", Chart)))
        self.assertEqual(tuple(s.action for s in review.steps), tuple(Action))
        self.assertTrue(all(s.app and s.verification and s.recovery for s in review.steps))
        self.assertNotIn("2026", repr(review))
        self.assertIs(self.proposal.validate(*self.begin(), **PARAMS), review)

    def test_need_distinct_matching_demos(self):
        for other in (self.first, demo(self.consent, 5, Chart.LINE), self.second[:-1],
                      self.second[::-1], self.second + self.first, list(self.second)):
            with self.assertRaises(InvalidProposal):
                propose((self.first, other), self.consent)
        with self.assertRaises(InvalidProposal):
            propose((self.first,), self.consent)

    def test_authorization_and_revocation(self):
        for flag in (False, 1, "yes", True):
            other = Consent(authorized=flag)
            with self.assertRaises(InvalidProposal):
                propose((self.first, self.second), other)
            if flag is not True:
                with self.assertRaises(InvalidProposal):
                    propose((demo(other, 5, Chart.BAR), demo(other, 12, Chart.LINE)), other)
        pending = self.begin()
        self.consent.revoke()
        with self.assertRaises(InvalidProposal):
            self.proposal.validate(*pending, **PARAMS)
        with self.assertRaises(InvalidProposal):
            propose((self.first, self.second), self.consent)
        with self.assertRaises(InvalidProposal):
            self.proposal.begin_validation(**PARAMS)
        self.proposal.delete()

    def test_no_raw_or_sensitive_fields(self):
        marker = "synthetic-private-marker"
        for i, event in enumerate(self.first):
            for bad in (event._replace(value=marker), event._replace(action=marker),
                        event._replace(sensitive=True), event._replace(sensitive=0),
                        event._replace(action=event.action.value), {"raw": marker}):
                changed = self.first[:i] + (bad,) + self.first[i+1:]
                with self.assertRaises(InvalidProposal) as error:
                    propose((changed, self.second), self.consent)
                self.assertNotIn(marker, str(error.exception))
                if isinstance(bad, Event):
                    self.assertNotIn(marker, repr(bad))

    def test_fixed_preference_and_new_review_after_edit(self):
        p = propose((self.first, demo(self.consent, 12, Chart.BAR)), self.consent)
        old = p.review
        self.assertEqual(old.slots, (Slot("week_start", date),))
        self.assertIs(old.fixed_chart, Chart.BAR)
        p.approve(old)
        with self.assertRaises(InvalidProposal):
            p.begin_validation(**PARAMS)
        new = p.edit(old, chart=Chart.LINE)
        with self.assertRaises(InvalidProposal):
            p.approve(old)
        with self.assertRaises(InvalidProposal):
            p.begin_validation(**PARAMS)
        p.approve(new)
        token = p.begin_validation(**PARAMS)
        self.assertIs(p.validate(token, self.permissions.check(token), **PARAMS), new)

    def test_edit_and_delete_invalidate_pending(self):
        p = self.proposal
        pending = self.begin()
        p.edit(p.review, chart=Chart.LINE)
        p.approve(p.review)
        with self.assertRaises(InvalidProposal):
            p.validate(*pending, **PARAMS)
        saved = p.review
        pending = self.begin()
        p.delete()
        for operation in (lambda: p.review, lambda: p.approve(saved),
                          lambda: p.edit(saved, chart=Chart.LINE),
                          lambda: p.validate(*pending, **PARAMS),
                          lambda: p.begin_validation(**PARAMS)):
            with self.assertRaises(InvalidProposal):
                operation()

    def test_ambiguous_parameters_and_substitution(self):
        p = self.proposal
        p.approve(p.review)
        for bad in (None, "last week", datetime(2026, 1, 19), date(2026, 1, 20),
                    [PARAMS["week_start"]], "line", date(9999, 12, 27)):
            for key in PARAMS:
                with self.assertRaises(InvalidProposal):
                    p.begin_validation(**{**PARAMS, key: bad})
        for change in (dict(chart=Chart.BAR), dict(week_start=date(2026, 1, 26))):
            with self.assertRaises(InvalidProposal):
                p.validate(*self.begin(), **{**PARAMS, **change})

    def test_permissions_required_each_time_and_no_replay(self):
        p = self.proposal
        pending = self.begin()
        p.validate(*pending, **PARAMS)
        with self.assertRaises(InvalidProposal):
            p.validate(*pending, **PARAMS)
        token = p.begin_validation(**PARAMS)
        with self.assertRaises(InvalidProposal):
            p.validate(token, pending[1], **PARAMS)
        with self.assertRaises(InvalidProposal):
            p.validate(token, self.permissions.check(token), **PARAMS)
        for key in GRANTS:
            for denied in (False, "true", 1):
                self.permissions.update(**{**GRANTS, key: denied})
                with self.assertRaises(InvalidProposal):
                    p.validate(*self.begin(), **PARAMS)

    def test_permission_revision_and_expiry(self):
        pending = self.begin()
        self.permissions.update(dashboard=False, numbers=True, export=True)
        self.permissions.update(**GRANTS)
        with self.assertRaises(InvalidProposal):
            self.proposal.validate(*pending, **PARAMS)
        with patch("canopy_brain.procedure_proposal.monotonic", side_effect=[10, 40]):
            with self.assertRaises(InvalidProposal):
                self.proposal.validate(*self.begin(), **PARAMS)
