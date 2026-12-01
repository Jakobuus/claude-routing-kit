"""The policy table, one row per line of the table in lib/tidy_policy.py, plus its edges."""
import itertools
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'plugins', 'routing-kit', 'lib'))
import tidy_policy as p
from tidy_policy import WorkspaceFacts as W, RunCopyFacts as C, RecordFacts as R

H, D = p.HOUR, p.DAY


def known(hint, age):
    """A workspace whose record, repo and base are all known."""
    return W(hint, age, record=True, repo=True, base=True)


class Workspace(unittest.TestCase):
    def check(self, facts, action):
        self.assertEqual(p.decide_workspace(facts)[0], action, facts)

    def test_table(self):
        rows = [
            # record, repo and base known; agent-open; 24 hours or more since the check
            (known('agent-open', 24 * H), p.SETTLE),
            (known('agent-open', 5 * D), p.SETTLE),
            # record, repo and base known; a note that says only leftover files are in it
            (known('leftovers', 5), p.SETTLE),
            (known('leftovers', 400 * D), p.SETTLE),
            # agent-open, younger than 24 hours
            (known('agent-open', 24 * H - 1), p.KEEP),
            (known('agent-open', 0), p.KEEP),
            # unsaved, or anything else
            (known('unsaved', 0), p.NEEDS_LOOK),
            (known('unsaved', 400 * D), p.NEEDS_LOOK),
            (known('whatever', 400 * D), p.NEEDS_LOOK),
            (known('', 400 * D), p.NEEDS_LOOK),
            (known('delete', 400 * D), p.NEEDS_LOOK),
            # record missing or unreadable, repo or base unknown, or the age unknown
            (W('leftovers', 5 * D, record=False, repo=True, base=True), p.NEEDS_LOOK),
            (W('leftovers', 5 * D, record=True, repo=False, base=True), p.NEEDS_LOOK),
            (W('leftovers', 5 * D, record=True, repo=True, base=False), p.NEEDS_LOOK),
            (W('agent-open', 5 * D, record=False, repo=True, base=True), p.NEEDS_LOOK),
            (W('agent-open', 5 * D, record=True, repo=False, base=True), p.NEEDS_LOOK),
            (W('agent-open', 5 * D, record=True, repo=True, base=False), p.NEEDS_LOOK),
            (W('agent-open', H, record=False, repo=True, base=True), p.NEEDS_LOOK),   # young, but it can never be settled
            (known('leftovers', None), p.NEEDS_LOOK),
            (known('agent-open', None), p.NEEDS_LOOK),
            (W('leftovers'), p.NEEDS_LOOK),                                           # nothing known at all
        ]
        for facts, action in rows:
            self.check(facts, action)

    def test_no_input_deletes(self):
        """Whatever the facts: the answer is settle, keep or needs_look, and settle only with every fact
        known and a hint that says the work was saved."""
        hints = p.CLASSES + ('', 'delete', 'whatever', 'LEFTOVERS')
        ages = (None, -5, 0, 1, 24 * H - 1, 24 * H, 30 * D, 400 * D, 10 ** 12)
        for hint, age, record, repo, base in itertools.product(hints, ages, (True, False), (True, False), (True, False)):
            facts = W(hint, age, record, repo, base)
            action, reason = p.decide_workspace(facts)
            self.assertIn(action, (p.SETTLE, p.KEEP, p.NEEDS_LOOK), facts)
            self.assertNotIn(action, ('delete', p.DELETE, p.DROP_EXTRAS), facts)
            self.assertTrue(reason, facts)
            if action == p.SETTLE:
                self.assertTrue(record and repo and base and age is not None and hint in ('leftovers', 'agent-open'), facts)
            if action == p.KEEP:
                self.assertTrue(hint == 'agent-open' and record and repo and base and age < 24 * H, facts)

    def test_unsaved_is_a_look_whatever_else_is_known(self):
        for age, record, repo, base in itertools.product((0, 1, H, D, 30 * D, 400 * D, 100000 * D), (True, False), (True, False), (True, False)):
            self.check(W('unsaved', age, record, repo, base), p.NEEDS_LOOK)

    def test_labels(self):
        self.assertEqual(p.state_label(*p.decide_workspace(known('leftovers', 0))), 'settled at the next tidy')
        self.assertEqual(p.state_label(*p.decide_workspace(known('agent-open', H))), 'rechecked at the next tidy')
        self.assertEqual(p.state_label(*p.decide_workspace(known('unsaved', 0))), 'needs a look')
        self.assertEqual(p.state_label(*p.decide_workspace(W('leftovers', 5))), 'needs a look')
        self.assertEqual(p.state_label(*p.decide_workspace(known('leftovers', None))), 'age unknown')
        self.assertEqual(p.state_label(*p.decide_workspace(known('unsaved', None))), 'age unknown')


class RunCopy(unittest.TestCase):
    def check(self, facts, action):
        self.assertEqual(p.decide_run_copy(facts)[0], action, facts)

    def test_table(self):
        rows = [
            # kept on purpose: at any age, owner or not
            (C('kept'), p.NEEDS_LOOK),
            (C('kept', owner_alive=True, age=5), p.NEEDS_LOOK),
            (C('kept', age=400 * D), p.NEEDS_LOOK),
            # pending, no live owner, ended more than 24 hours ago (or nobody can tell when)
            (C('pending', age=24 * H + 1), p.NEEDS_LOOK),
            (C('pending', age=None), p.NEEDS_LOOK),
            # anything else
            (C('pending', age=24 * H), p.KEEP),
            (C('pending', age=5), p.KEEP),
            (C('pending', owner_alive=True, age=400 * D), p.KEEP),
            (C('done', age=400 * D), p.KEEP),
            (C('', age=400 * D), p.KEEP),
            (C('gone', age=None), p.KEEP),
            # a manifest that cannot be read, no live owner: once the files are over 24 hours old (or nobody can tell)
            (C('', age=24 * H + 1, manifest_unknown=True), p.NEEDS_LOOK),
            (C('', age=None, manifest_unknown=True), p.NEEDS_LOOK),
            (C('', age=24 * H, manifest_unknown=True), p.KEEP),
            (C('', owner_alive=True, age=400 * D, manifest_unknown=True), p.KEEP),
        ]
        for facts, action in rows:
            self.check(facts, action)

    def test_only_two_answers(self):
        for cleanup, alive, age, bad in itertools.product(('', 'kept', 'pending', 'done', 'x'), (True, False), (None, 0, D, 2 * D), (True, False)):
            self.assertIn(p.decide_run_copy(C(cleanup, alive, age, bad))[0], (p.KEEP, p.NEEDS_LOOK))


class Record(unittest.TestCase):
    def check(self, facts, action):
        self.assertEqual(p.decide_record(facts)[0], action, facts)

    def test_table(self):
        rows = [
            (R(31 * D), p.DELETE),
            (R(30 * D), p.DELETE),
            (R(30 * D - 1), p.KEEP),
            (R(31 * D, has_leftovers=True, has_branch=True), p.DELETE),
            (R(5 * D, merged=True, has_leftovers=True), p.DROP_EXTRAS),
            (R(5 * D, merged=True, has_branch=True), p.DROP_EXTRAS),
            (R(5 * D, merged=True), p.KEEP),                            # nothing to free
            (R(5 * D, merged=False, has_leftovers=True, has_branch=True), p.KEEP),
            (R(5 * D, merged=None, has_leftovers=True), p.KEEP),
            (R(None), p.KEEP),                                           # unknown age
            (R(None, merged=True, has_branch=True), p.DROP_EXTRAS),
            # held back at any age, one row per fact
            (R(400 * D, has_wt=True), p.KEEP),
            (R(400 * D, settling=True), p.KEEP),
            (R(400 * D, kept_copy=True), p.KEEP),
            (R(400 * D, owner_alive=True), p.KEEP),
            (R(400 * D, held=True), p.KEEP),
            (R(400 * D, manifest_unknown=True), p.KEEP),
            (R(5 * D, merged=True, has_leftovers=True, has_wt=True), p.KEEP),
            (R(5 * D, merged=True, has_leftovers=True, manifest_unknown=True), p.KEEP),
        ]
        for facts, action in rows:
            self.check(facts, action)

    def test_every_protective_fact_keeps_at_any_age(self):
        for fact in ('has_wt', 'settling', 'kept_copy', 'owner_alive', 'held', 'manifest_unknown'):
            for age in (None, 0, 29 * D, 31 * D, 4000 * D):
                for merged in (None, True, False):
                    self.check(R(age, merged=merged, has_leftovers=True, has_branch=True, **{fact: True}), p.KEEP)

    def test_merged_is_asked_only_when_it_matters(self):
        self.assertTrue(p.asks_merged_record(R(5 * D, has_branch=True)))
        self.assertTrue(p.asks_merged_record(R(None, has_leftovers=True)))
        self.assertFalse(p.asks_merged_record(R(5 * D)))
        self.assertFalse(p.asks_merged_record(R(31 * D, has_branch=True)))
        self.assertFalse(p.asks_merged_record(R(5 * D, has_branch=True, held=True)))
        self.assertFalse(p.asks_merged_record(R(5 * D, has_branch=True, has_wt=True)))
        self.assertFalse(p.asks_merged_record(R(5 * D, has_branch=True, manifest_unknown=True)))


class Numbers(unittest.TestCase):
    def test_named_numbers(self):
        self.assertEqual(p.AGENT_OPEN_WAIT, 24 * 3600)
        self.assertEqual(p.RUN_OVER_WAIT, 24 * 3600)
        self.assertEqual(p.RECORD_KEEP, 30 * 86400)
        self.assertEqual(p.LEFTOVERS_CAP, 100 * 10 ** 6)
        self.assertEqual(p.WARN_BYTES, 10 * 10 ** 9)


if __name__ == '__main__':
    unittest.main()
