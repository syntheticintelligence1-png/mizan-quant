import unittest
from copy import deepcopy

from ..native_grid.replay import won, dataset
from .__main__ import evaluate
from .certificate import certify


class TestMatched(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.w, cls.u = won(), dataset()
        cls.both = cls.w + cls.u
        cls.joined = evaluate(cls.both)

    def test_every_prefix_and_all_grids(self):
        count = 0
        for n in (10, 20, 50):
            for rs in (self.w, self.u, self.both):
                d = evaluate(rs, n)
                c = d["certificate"]
                self.assertTrue(c["matched_path_dominance"])
                self.assertTrue(d["comparison"]["strict_gross_win"])
                self.assertIsNone(d["comparison"]["strict_net_win"])
                self.assertEqual(d["before"]["fills"], d["after"]["fills"])
                self.assertEqual(c["raw_balance_violations"], 0)
                count += c["decisions"]
        self.assertEqual(count, 402)

    def test_causality(self):
        changed = evaluate([dict(row, p60_v3_1bp=1) for row in self.both])
        for before, after in zip(self.joined["new_ledger"], changed["new_ledger"], strict=True):
            self.assertEqual(before["cycle"], after["cycle"])
            self.assertEqual(before.get("pricing"), after.get("pricing"))
        self.assertNotEqual(self.joined["after"]["trade_markout_usd"],
                            changed["after"]["trade_markout_usd"])
        prefix = evaluate([r for r in self.both if r["blk"] <= 26616736])
        self.assertEqual(prefix["new_ledger"], self.joined["new_ledger"][:prefix["decisions"]])

    def test_one_unit_taker_gas(self):
        for rows, boundary in ((self.w, 1725), (self.u, 7408), (self.both, 5774)):
            d = evaluate(rows)
            self.assertEqual(d["after_gas"]["max_extra_units_same_path"], boundary)
            at = evaluate(rows, extra_units=boundary)
            beyond = evaluate(rows, extra_units=boundary + 1)
            self.assertTrue(at["certificate"]["matched_path_dominance"])
            self.assertGreater(beyond["certificate"]["different_allocations"], 0)

    def test_faulted_wallet_and_summary(self):
        fake = deepcopy(self.joined)
        fake["new_ledger"][-1]["cycle"]["wallet"] = (0, 0)
        with self.assertRaises(ArithmeticError):
            certify(fake, self.both)
        fake = deepcopy(self.joined)
        fake["after"]["exact"]["markout"] += 1
        with self.assertRaises(ArithmeticError):
            certify(fake, self.both)

    def test_credit_is_not_repriced(self):
        rows = [r for r in self.joined["new_ledger"] if r["cycle"]["charge"]]
        self.assertTrue(rows)
        for r in rows:
            t = r["pricing"]["cycle"]
            self.assertEqual(t["old_fee"], t["new_fee"])
            self.assertEqual(t["debit"], r["cycle"]["charge"])
            self.assertLessEqual(t["debit"], r["cycle"]["available"])

    def test_exogenous_clock_stress_is_not_a_pass(self):
        d = evaluate(self.both, 50, arm="blind")
        self.assertFalse(d["comparison"]["strict_gross_win"])
        self.assertFalse(d["certificate"]["matched_path_dominance"])
