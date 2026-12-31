from copy import deepcopy
from dataclasses import replace
from fractions import Fraction
from unittest import TestCase

from ..continuation.amm import Pool, Q96
from ..continuation.frontier import Flow
from ..continuation.replay import Market
from ..lot.quote import rival_clock
from ..native_grid.inverse import MIN_FEE, OVERRIDE_FEE_FLAG
from ..native_grid.replay import won, dataset
from ..native_grid.schedule import Anchors
from ..realized.cycle import Cycle, PRICE_SCALE
from ..realized.replay import run
from ..reserve.policy import Transport
from .__main__ import evaluate
from .account import attribute
from .policy import EnvelopeEngine, clears_roots, covered, displaced, output_bounds


class EnvelopeChecks(TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tapes = (won(), dataset(), won()+dataset())
        cls.results = [evaluate(rows) for rows in cls.tapes]

    def test_orientation(self):
        a = Anchors(12, 12, 10, 14, Q96)
        b = replace(a, low=15, high=17)
        self.assertTrue(displaced(a, b, 18, True))
        self.assertTrue(displaced(b, a, 9, False))
        self.assertFalse(displaced(a, b, 17, True))
        self.assertFalse(displaced(b, a, 10, False))
        self.assertFalse(displaced(a, replace(b, low=14), 18, True))
        self.assertTrue(covered(Cycle(PRICE_SCALE, -6), a))
        self.assertFalse(covered(Cycle(PRICE_SCALE, -7), a))
        self.assertTrue(covered(Cycle(-PRICE_SCALE, 18), a))
        self.assertFalse(covered(Cycle(-PRICE_SCALE, 17), a))
        self.assertFalse(covered(Cycle(), a))

    def test_exact_reciprocal(self):
        market = Market.prior(won()[0], 1, 10)
        p = Pool(Q96 * 2, 10**18)
        for eth0, c in ((True, Flow(-1, 4)), (False, Flow(-4, 1))):
            m = replace(market, rivals=(("test", p, 100, eth0),))
            self.assertTrue(clears_roots(c, m))
            self.assertFalse(clears_roots(Flow(c.eth, c.cash-1), m))
            self.assertTrue(clears_roots(Flow(-c.eth, -c.cash), m))

    def test_bounds_both_directions(self):
        for row in self.tapes[-1]:
            a = Anchors.read(Market.prior(row, 1, 10))
            for d in (True, False):
                for x in (1, 27283617, 2**64):
                    rates = [Fraction(p, PRICE_SCALE) for p in (a.low, a.high)]
                    expected = sorted(int(x*r if d else x/r) for r in rates)
                    self.assertEqual(list(output_bounds(a, d, x)), expected)

    def test_primary(self):
        for n in (10, 20, 50):
            for i, rows in enumerate(self.tapes):
                r = self.results[i] if n == 10 else evaluate(rows, n)
                self.assertEqual(r["certificate"]["different_allocations"], 1)
                self.assertTrue(r["comparison"]["strict_gross_win"])
                self.assertIsNone(r["comparison"]["strict_net_win"])
                self.assertEqual(r["after"]["fills"], r["before"]["fills"]+1)
                self.assertEqual(r["funding"]["checks"], r["decisions"])
                self.assertEqual(r["before"]["mints"], r["after"]["mints"])
                self.assertGreater(r["attribution"]["numerators"]["execution"], 0)

    def test_inversion_and_fallback(self):
        seen = set()

        def check(offer, down, book, x):
            a = offer.solve(down, x)
            rule = a["rule"]
            if rule not in ("extend", "repair", "dispersion"):
                return
            seen.add(rule)
            fee = a["new_fee"]
            self.assertEqual(offer.override(down, x), fee | OVERRIDE_FEE_FLAG)
            self.assertEqual(offer.decision(down, x), (fee, 0))
            prior = Transport(offer.live, offer.template, offer.residual)
            self.assertEqual(replace(offer, previous=None).solve(down, x),
                             prior.solve(down, x))
            pool = offer.position.pool
            if rule == "dispersion":
                self.assertGreaterEqual(a["final_output"], a["unanimous_bound"])
                self.assertLessEqual(a["lot_out"]-a["final_output"], a["top"]-a["cap"])
            else:
                self.assertLess(a["prior_output"], a["strikes"][0])
                self.assertGreaterEqual(a["final_output"], a["goal"])
                self.assertLessEqual(a["final_output"], a["cap"])
                first = a["first_fee"]
                if first > MIN_FEE:
                    self.assertGreater(pool.swap(x, first-1, down)[0], a["cap"])
                if rule == "extend":
                    self.assertEqual(first, fee)
                    same = offer.live.original.anchors
                    self.assertEqual(replace(offer, previous=same).quote(down, x),
                                     prior.quote(down, x))
                else:
                    self.assertGreaterEqual(a["matched_micro"], 0)
                    self.assertLess(pool.swap(x, fee+1, down)[0], a["goal"])
            self.assertEqual(a, offer.solve(down, x))

        for rows, proxy in [(self.tapes[0], False), (self.tapes[1], False),
                            (self.tapes[2], True)]:
            e = EnvelopeEngine()
            run(rows, 10, proxy, arms=("cycle",), clock=rival_clock, wrap=e.post,
                gate=e.gate, factory=e.mint, advance=e.advance, audit_route=check)
        self.assertEqual(seen, {"extend", "repair", "dispersion"})

    def test_gas_boundary(self):
        for rows, r in zip(self.tapes, self.results, strict=True):
            n = r["after_gas"]["max_extra_units_same_path"]

            def path(result):
                return [row["cycle"]["fill"] for row in result["new_ledger"]]

            self.assertEqual(path(r), path(evaluate(rows, extra=n)))
            self.assertNotEqual(path(r), path(evaluate(rows, extra=n+1)))

    def test_prefix_and_label_independence(self):
        for rows, ref in zip(self.tapes, self.results, strict=True):
            end = ref["new_ledger"][-2]["block"]
            mutated = [dict(row, p60_v3_1bp=1) for row in rows if row["blk"] <= end]
            r = evaluate(mutated)
            self.assertNotEqual(r["after"]["trade_markout_usd"], ref["after"]["trade_markout_usd"])
            for e, f in zip(r["new_ledger"], ref["new_ledger"][:-1], strict=True):
                self.assertEqual(e["cycle"], f["cycle"])
                self.assertEqual(e.get("pricing"), f.get("pricing"))

    def test_one_unit_corruption(self):
        r = deepcopy(self.results[0])
        r["new_ledger"][-1]["cycle"]["roll"] = Flow(1, 0)
        with self.assertRaises(ArithmeticError):
            attribute(r)

    def test_outside_grids(self):
        r = evaluate(self.tapes[1], 8)
        self.assertFalse(r["comparison"]["strict_gross_win"])
        self.assertIsNone(r["comparison"]["strict_net_win"])

    def test_proxy_failure_is_visible(self):
        r = evaluate(self.tapes[-1], 20, True)
        self.assertFalse(r["comparison"]["strict_gross_win"])
        self.assertLess(r["after"]["exact"]["end"], r["before"]["exact"]["end"])
