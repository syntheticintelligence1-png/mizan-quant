from copy import deepcopy
from random import Random
from unittest import TestCase

from ..continuation.amm import Q96, PIP, sqrt_at_tick
from ..continuation.frontier import Flow
from ..continuation.replay import Market
from ..lot.quote import rival_clock
from ..native_grid.replay import dataset, won
from ..native_grid.schedule import Anchors
from ..realized.replay import run
from .__main__ import evaluate
from .book import min_depth, compact, renew, Compact
from .capital import measure


class CompactTests(TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tapes = (won(), dataset(), won()+dataset())
        cls.cases = [evaluate(rows) for rows in cls.tapes]

    def test_minimum_depth_by_cross_products(self):
        rnd = Random(0)
        for _ in range(5000):
            L = rnd.randrange(1, 1 << 105)
            s = sqrt_at_tick(rnd.randrange(-887000, 887000))
            cash = rnd.randrange(1, 1 << 60)
            x = min_depth(L, s, cash)
            self.assertTrue(1 <= x <= L)
            self.assertLessEqual(cash*Q96*PIP*(L-x), L*x*s)
            self.assertGreater(cash*Q96*PIP*(L-x+1), L*(x-1)*s)
        with self.assertRaises(ValueError):
            min_depth(1, 1, 0)

    def test_mint_principal_conservation(self):
        for row in self.tapes[-1]:
            m = Market.prior(row, 1, 10)
            a = Anchors.read(m)
            for wallet in (Flow(10**18, 10**9), Flow(3*10**18, 10**8)):
                b = compact(a, m, wallet, (), None)
                self.assertEqual(wallet, Flow(*b.mint).after(Flow(*b.idle)))
                self.assertTrue(min(b.idle) >= 0)
                burn = b.burn(b.pool.sqrt)
                self.assertTrue(all(0 <= x-y <= 2 for x,y in zip(b.mint, burn)))

    def test_identical_allocations_and_restoration(self):
        for i, case in enumerate(self.cases):
            self.assertEqual(case["before_capital"]["modify_calls"], (18,2,14)[i])
            self.assertEqual(case["after_capital"]["modify_calls"], (7,1,7)[i])
            self.assertEqual(case["after_capital"]["restored"], {"same": case["decisions"]})
            self.assertEqual(case["certificate"]["different_allocations"], 0)
            self.assertTrue(case["comparison"]["strict_gross_win"])
            self.assertIsNone(case["comparison"]["strict_net_win"])

    def test_fixed_idle_tight(self):
        for case in self.cases:
            f = case["after_capital"]["fixed_idle"]
            for i, asset in enumerate(("eth", "cash")):
                idle = [r["cycle"]["capital"]["idle"][i] for r in case["new_ledger"]
                        if r["cycle"]["mint"]]
                self.assertTrue(all(x >= f[asset] for x in idle))
                self.assertIn(f[asset], idle)

    def test_corrupted_idle_rejected(self):
        rows = deepcopy(self.cases[-1]["new_ledger"])
        rows[0]["cycle"]["capital"]["idle"] = (0, 0)
        with self.assertRaises(ArithmeticError):
            measure(dict(ledger=rows, initial=self.cases[-1]["initial"]))

    def test_causal_clock_and_pricing(self):
        rows = [dict(r, p60_v3_1bp=1, mizan_pre=dict(r["mizan_pre"], liquidity="1"))
                for r in self.tapes[-1] if r["blk"] <= 26617548]
        other = run(rows, arms=("cycle",), wrap=Compact.post, clock=rival_clock,
                    factory=compact, gate=renew)
        for u,v in zip(self.cases[-1]["new_ledger"], other["ledger"]):
            self.assertEqual(u.get("pricing"),v.get("pricing"))
            self.assertEqual({k:w for k,w in u["cycle"].items() if k!="capital"},v["cycle"])

    def test_cost_boundary(self):
        for tape, case in zip(self.tapes, self.cases):
            n = case["after_gas"]["max_extra_units_same_path"]
            def path(obj):
                return [r["cycle"]["fill"] for r in obj["new_ledger"]]
            self.assertEqual(path(case),path(evaluate(tape,extra=n)))
            self.assertNotEqual(path(case),path(evaluate(tape,extra=n+1)))

    def test_rich_venue_guard(self):
        for tape in self.tapes:
            r = evaluate(tape,proxy=True)
            self.assertTrue(r["comparison"]["strict_gross_win"])
            self.assertIsNone(r["comparison"]["strict_net_win"])
            for e in r["new_ledger"]:
                t = e.get("pricing",{}).get("cycle",{})
                if t.get("rule") == "retained":
                    self.assertGreater(t["final_output"],t["bound"])
                    self.assertLessEqual(t["lot_out"]-t["final_output"],t["allowance"])
