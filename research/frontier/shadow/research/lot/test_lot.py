from random import Random
from unittest import TestCase

from ..native_grid.replay import dataset, won
from ..realized.replay import run
from .__main__ import evaluate
from .quote import Lot, rival_clock, slack


class LotTest(TestCase):
    @classmethod
    def setUpClass(cls):
        cls.rows = won() + dataset()
        cls.cases = {n: evaluate(cls.rows, n) for n in (10, 20, 50)}

    def test_tied_slack_maximum(self):
        rng = Random(324)
        for _ in range(5000):
            thresholds = sorted(rng.randrange(1, 20) for _ in range(8))
            output = rng.randrange(30)
            count, toll = slack(thresholds, output)
            self.assertEqual(count, sum(t <= output for t in thresholds))
            if count < 2:
                self.assertEqual(0, toll)
            else:
                self.assertEqual(count, sum(t <= output-toll for t in thresholds))
                self.assertLess(sum(t <= output-toll-1 for t in thresholds), count)

    def test_historical_reconciliation(self):
        for n, case in self.cases.items():
            for r in (case, evaluate(won(), n), evaluate(dataset(), n)):
                self.assertTrue(r["comparison"]["strict_gross_win"])
                self.assertIsNone(r["comparison"]["strict_net_win"])
                self.assertEqual(r["before"]["fills"], r["after"]["fills"])
                self.assertIsNone(r["after"]["maker_gas_usd"])
                self.assertEqual(r["certificate"]["different_allocations"],
                                 int(n == 50 and r is case))

    def test_translation(self):
        for n, case in self.cases.items():
            entry = next(e for e in case["new_ledger"] if e["block"] == 26616575)
            rank = entry["ranking"]["cycle"]
            group = rank["translated"]
            self.assertEqual(len(group), 4*n//5)
            self.assertEqual({g["toll"] for g in group}, {32790887895581})
            for g in group:
                self.assertEqual(g["score"], g["prior"] - g["toll"] + g["error"])
            leader = max(group, key=lambda g: (g["score"], -g["x"]))
            self.assertEqual(leader["x"], rank["lot_choice"])
            self.assertEqual(rank["local_preserved"], n != 50)
            self.assertEqual(rank["retention_slack"] >= 0, n != 50)
            self.assertEqual(rank["activation_choice"] == rank["lot_choice"], n != 50)
            self.assertGreater(rank["margin"], 0)

    def test_credit_recomputed(self):
        for case in self.cases.values():
            paid = [e["cycle"] for e in case["new_ledger"] if e["cycle"]["charge"]]
            self.assertEqual(1, len(paid))
            for v in paid:
                self.assertLessEqual(v["charge"], v["available"])
                self.assertEqual(v["after"]["spent"] - v["before"]["spent"], v["charge"])

    def test_independent_of_depth_postmarks_and_future(self):
        rows = [dict(r, mizan_pre=dict(r["mizan_pre"], liquidity="1"), p60_v3_1bp=1)
                for r in self.rows if r["blk"] <= 26617548]
        replay = run(rows, arms=("cycle",), wrap=Lot.post, clock=rival_clock)
        for e, f in zip(replay["ledger"], self.cases[10]["new_ledger"]):
            self.assertEqual(e["cycle"], f["cycle"])
            self.assertEqual(e.get("pricing"), f.get("pricing"))
        self.assertNotEqual(replay["metrics"]["cycle"]["trade_markout_usd"],
                            self.cases[10]["after"]["trade_markout_usd"])

    def test_equal_clocks(self):
        for n in self.cases:
            r = evaluate(self.rows, n, "clock")
            self.assertEqual(r["before"], self.cases[n]["before"])
            self.assertEqual(r["after"], self.cases[n]["after"])

    def test_gas_exact(self):
        for rows, limit in ((won(), 750), (dataset(), 7408), (self.rows, 3824)):
            case = evaluate(rows)
            self.assertEqual(case["after_gas"]["max_extra_units_same_path"], limit)
            def path(r):
                return [e["cycle"]["fill"] for e in r["new_ledger"]]
            self.assertEqual(path(case), path(evaluate(rows, extra=limit)))
            self.assertNotEqual(path(case), path(evaluate(rows, extra=limit+1)))

    def test_proxy_cannot_promote(self):
        count = 0
        for rows in (won(), dataset(), self.rows):
            r = evaluate(rows, 50, "proxy")
            self.assertTrue(r["proxy"])
            self.assertIsNone(r["comparison"]["strict_net_win"])
            self.assertTrue(r["comparison"]["strict_gross_win"])
            for row in r["new_ledger"]:
                t = row.get("pricing", {}).get("cycle", {})
                if t.get("rule") == "unanimous":
                    count += 1
                    self.assertEqual(t["cleared_after"], 8)
        self.assertGreater(count, 0)

    def test_no_second_roll_without_fee_growth(self):
        r = evaluate(won(), 10, "proxy")
        events = r["new_ledger"]
        for i, e in enumerate(events[1:], 1):
            state = e["cycle"]["before"]
            if state["eth"] and not state["pending"] and not any(events[i-1]["cycle"]["growth_x128"]):
                self.assertFalse(e["cycle"]["mint"])
