from copy import deepcopy
from random import Random
import unittest

from ..compact.book import compact
from ..continuation.amm import NoLiquidity, Q96
from ..continuation.frontier import Flow, ZERO
from ..continuation.replay import Market
from ..native_grid.portfolio import Position
from ..native_grid.schedule import Anchors
from ..native_grid.replay import won, dataset
from ..realized.cycle import Cycle
from .__main__ import evaluate
from .audit import replay_capital
from .policy import allocate, cap_fee, opening


class ReserveTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tapes = (won(), dataset(), won()+dataset())
        cls.results = [evaluate(rows) for rows in cls.tapes]

    def test_markout_and_funding(self):
        for i, r in enumerate(self.results):
            self.assertTrue(r["comparison"]["strict_gross_win"])
            self.assertIsNone(r["comparison"]["strict_net_win"])
            self.assertEqual(r["certificate"]["different_allocations"], 0)
            self.assertGreater(float(r["funding"]["opening_usd"]),
                               float(r["before_capital"]["fixed_idle_initial_usd"]))
            self.assertEqual(r["funding"]["checks"], r["decisions"])
            self.assertEqual(r["after"]["fills"], (1, 3, 4)[i])
            self.assertGreaterEqual(min(r["certificate"]["terminal_delta"].values()), 0)

    def test_all_grids(self):
        for n in (10, 20, 50):
            for i, tape in enumerate(self.tapes):
                r = self.results[i] if n == 10 else evaluate(tape,n)
                self.assertEqual(r["certificate"]["different_allocations"], 0)
                self.assertTrue(r["comparison"]["strict_gross_win"])
                self.assertEqual(r["funding"]["reserve"], self.results[i]["funding"]["reserve"])

    def test_exact_minimum_fee(self):
        rnd = Random(281)
        checks = 0
        for row in self.tapes[-1]:
            m = Market.prior(row, 1, 10)
            a = Anchors.read(m)
            b = compact(a, m, Flow(2*10**18, 2600*10**6), (), Cycle())
            if b.bid and b.ask:
                continue
            p = Position(b,b.pool)
            for down in (True, False):
                for _ in range(12):
                    x = rnd.randrange(1, 10000000)
                    if down:
                        x = x*10**18//m.mark
                    try:
                        b.pool.swap(x,50,down)
                    except NoLiquidity:
                        continue
                    bound = b.pool.swap(x, rnd.randrange(50,50001),down)[0]
                    f = cap_fee(p,down,x,bound,50)
                    self.assertLessEqual(b.pool.swap(x,f,down)[0],bound)
                    if f > 50:
                        self.assertGreater(b.pool.swap(x,f-1,down)[0],bound)
                    checks += 1
        self.assertGreater(checks, 500)

    def test_no_access_to_reserve(self):
        for r in self.results:
            report = dict(initial=r["initial"], ledger=r["new_ledger"])
            reserve = Flow(**r["funding"]["reserve"])
            self.assertEqual(replay_capital(report,reserve), r["funding"])
            bound = Flow(**r["after_capital"]["fixed_idle"])
            replay_capital(report,bound)
            for inc in (Flow(1,0),Flow(0,1)):
                with self.assertRaises(ArithmeticError):
                    replay_capital(report,bound.after(inc))

    def test_no_capital_or_fee_growth_creation(self):
        r = self.results[2]
        report = dict(initial=r["initial"],ledger=deepcopy(r["new_ledger"]))
        report["ledger"][-1]["cycle"]["growth_x128"] = (1,2,3,4)
        with self.assertRaises(ArithmeticError):
            replay_capital(report,Flow(**r["funding"]["reserve"]))

    def test_exact_position_bound(self):
        for row in self.tapes[0]:
            m = Market.prior(row, 1, 10)
            a = Anchors.read(m)
            w = Flow(2*10**18,2600*10**6)
            b = compact(a,m,w,(),Cycle())
            if b.bid and b.ask:
                continue
            self.assertEqual(opening(b,w,[],m.mark), ZERO)
            with self.assertRaises(NoLiquidity):
                allocate(b,w,w)
            reserve = Flow(10**18,1300*10**6)
            candidate = allocate(b,w,reserve)
            self.assertTrue(Flow(*candidate.idle).funds(reserve))
            if candidate.pool.liquidity < b.pool.liquidity:
                s = b.pool.sqrt
                lo, mid, hi = [p for p,_ in b.pool.ticks]
                x,y = (lo, mid) if b.bid else (mid, hi)
                L = candidate.pool.liquidity+1
                self.assertTrue(L*Q96*(y-s) > reserve.eth*s*y or
                                L*(s-x) > reserve.cash*Q96)

    def test_prefix_and_postmark_independence(self):
        rows = [dict(row, p60_v3_1bp=1) for row in self.tapes[-1] if row["blk"]<=26617548]
        r = evaluate(rows)
        ref = self.results[-1]
        self.assertEqual(r["funding"]["reserve"], ref["funding"]["reserve"])
        for e,f in zip(r["new_ledger"],ref["new_ledger"]):
            self.assertEqual(e["cycle"],f["cycle"])
            self.assertEqual(e.get("pricing"),f.get("pricing"))

    def test_residual_restores_split(self):
        a = evaluate(self.tapes[1],50,residual=False)
        b = evaluate(self.tapes[1],50)
        self.assertFalse(a["comparison"]["strict_gross_win"])
        self.assertGreater(a["certificate"]["different_allocations"],0)
        self.assertTrue(b["comparison"]["strict_gross_win"])
        self.assertEqual(b["certificate"]["different_allocations"],0)

    def test_gas_boundaries(self):
        for rows,r in zip(self.tapes,self.results):
            n = r["after_gas"]["max_extra_units_same_path"]
            def path(report):
                return [row["cycle"]["fill"] for row in report["new_ledger"]]
            self.assertEqual(path(r),path(evaluate(rows,extra=n)))
            self.assertNotEqual(path(r),path(evaluate(rows,extra=n+1)))

    def test_two_ranges(self):
        r = evaluate(self.tapes[-1],proxy=True)
        self.assertEqual(r["funding"]["reserve"],ZERO._asdict())
        charges = [e["pricing"]["cycle"] for e in r["new_ledger"] if "pricing" in e
                   and e["pricing"]["cycle"]["rule"]=="both_costs"]
        self.assertTrue(charges)
        for t in charges:
            self.assertGreater(t["final_output"],t["bound"])
            self.assertLessEqual(t["compact_output"]-t["final_output"], t["rival_budget"])
