import unittest

from ..continuation.frontier import Flow, ZERO
from ..native_grid.replay import won, dataset
from .cycle import Cycle, risk_cost
from .replay import run, Anchors


class TestRealizedReplay(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.rows = won() + dataset()
        cls.full = run(cls.rows)

    def test_orders_and_round_trip(self):
        for arm in self.full["metrics"]:
            total, w = ZERO, Flow(**self.full["initial"])
            for r in self.full["ledger"]:
                item = r[arm]
                before, after = Cycle(**item["before"]), Cycle(**item["after"])
                d = item["delta"]
                if item["charge"]:
                    self.assertEqual(item["charge"], risk_cost(d, Anchors(**r["anchors"])))
                self.assertLessEqual(item["charge"], before.available)
                total = total.after(d)
                self.assertEqual((after.eth, after.cash), total)
                w = w.after(item["roll"]).after(d)
                self.assertTrue(w.funds(ZERO))
                self.assertEqual(w, item["wallet"])
                f = item["fill"]
                if f == ZERO:
                    self.assertEqual(before, after)
                    self.assertEqual(item["charge"], 0)
                else:
                    self.assertTrue(50 <= item["fee"] <= 50000)
                    self.assertEqual(r["input_raw"], max(f) + sum(x[1] for x in item["legs"]))

    def test_released_surplus_and_ablation(self):
        ledger = self.full["ledger"]
        charged = [r for r in ledger if r["cycle"]["charge"]]
        self.assertEqual(len(charged), 1)
        r = charged[0]
        self.assertEqual(r["block"], 26617548)
        entry = r["cycle"]
        self.assertEqual((entry["available"], entry["charge"]), (128207, 28291))
        self.assertEqual(r["no_credit"]["fill"], ZERO)
        self.assertEqual(self.full["metrics"]["cycle"]["mints"], 4)
        self.assertEqual(self.full["metrics"]["all_updates"]["mints"], 18)
        self.assertFalse(any(x["no_credit"]["charge"] for x in ledger))
        self.assertGreater(self.full["metrics"]["cycle"]["exact"]["end"],
                           self.full["metrics"]["no_credit"]["exact"]["end"])

    def test_future_marks_and_suffix_cannot_affect_decisions(self):
        changed = run([dict(r, p60_v3_1bp=1) for r in self.rows], arms=("cycle",))
        for a, b in zip(self.full["ledger"], changed["ledger"], strict=True):
            self.assertEqual(a["cycle"], b["cycle"])
        self.assertNotEqual(changed["metrics"]["cycle"]["exact"]["markout"],
                            self.full["metrics"]["cycle"]["exact"]["markout"])
        self.assertEqual(changed["metrics"]["cycle"]["exact"]["end"],
                         self.full["metrics"]["cycle"]["exact"]["end"])
        prefix = run([r for r in self.rows if r["blk"] <= 26617548], arms=("cycle",))
        self.assertEqual([r["cycle"] for r in prefix["ledger"]],
                         [r["cycle"] for r in self.full["ledger"] if r["block"] <= 26617548])

    def test_router_price_revealed_after_state(self):
        rs = [r for r in self.rows if r["blk"] <= 26617548]
        altered = [dict(r, eff_gas_price_wei=10**15) if r["blk"] == 26617548 else r for r in rs]
        r = run(altered, arms=("cycle",))["ledger"][-1]
        old = next(x for x in self.full["ledger"] if x["block"] == 26617548)
        self.assertEqual(r["lagged_wei"], old["lagged_wei"])
        self.assertEqual(r["cycle"]["before"], old["cycle"]["before"])
        self.assertEqual(r["cycle"]["start_sqrt"], old["cycle"]["start_sqrt"])
        self.assertEqual(r["cycle"]["charge"], 0)
        self.assertEqual(r["cycle"]["fill"], ZERO)
        self.assertNotEqual(old["cycle"]["fill"], ZERO)

    def test_blind_clock_independent_of_own_depth(self):
        rows = [dict(r, mizan_pre=dict(r["mizan_pre"], liquidity="1")) for r in self.rows]
        new = run(rows, arms=("blind",))
        self.assertEqual(new["metrics"]["blind"], self.full["metrics"]["blind"])

    def test_all_ladders(self):
        for steps in (10, 20, 50):
            d = run(self.rows, steps, arms=("cycle",))
            m = d["metrics"]["cycle"]
            self.assertEqual(m["fills"], 4)
            self.assertGreater(m["exact"]["markout"], 0)
            self.assertIsNone(m["maker_net_markout_usd"])
            self.assertEqual(m["taker_activation_units"], 460000)

    def test_one_extra_gas_unit_flips_route(self):
        from unittest.mock import patch
        from ..continuation.replay import Market
        from ..native_grid.inverse import up
        from ..continuation.frontier import WEI
        from .headroom import path_limit
        from dataclasses import replace
        original = Market.raw_book
        limit = path_limit(self.rows, self.full)
        self.assertEqual(limit["max_extra_units_same_path"], 5774)
        for extra in (5774, 5775):
            def increase(m, down, x):
                book = original(m, down, x)
                wei = m.gas_wei * (115000 + extra)
                return replace(book, cost=up(wei * m.mark, WEI) if down else wei)
            with patch.object(Market, "raw_book", increase):
                test = run(self.rows, arms=("cycle",))
            before = [r["cycle"]["fill"] for r in self.full["ledger"]]
            after = [r["cycle"]["fill"] for r in test["ledger"]]
            self.assertEqual(before == after, extra == 5774)
