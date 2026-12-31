from dataclasses import replace
from random import Random
import unittest

from ..continuation.frontier import WEI
from ..continuation.replay import Market
from ..native_grid.centered import offset
from ..native_grid.inverse import MAX_FEE, OVERRIDE_FEE_FLAG, up
from ..native_grid.portfolio import Position
from ..native_grid.replay import dataset, won
from ..native_grid.schedule import Anchors
from ..realized.quote import Offer
from .offer import Reserve, Tariff, cost


class TestTariff(unittest.TestCase):
    def test_two_roundings_and_walkaway(self):
        mark = 1463_621334
        g = 73_811_895
        self.assertEqual(cost(g, 115000, mark, True), up(g * 115000 * mark, WEI))
        r = Reserve(((4, 2), (9, 6), (9, 6), (10, 7)), 3)
        self.assertEqual(r.targets(1), [5, 10, 10, 11])
        self.assertEqual(r.strike(1, 10, True), (10, 3, 2))
        self.assertEqual(r.strike(1, 11, True), (10, 4, 3))
        self.assertEqual(r.strike(1, 11, False), (11, 4, 4))
        self.assertEqual(r.strike(1, 5, True), (5, 1, 1))

    def test_exact_reserve_minimum(self):
        rng = Random(20261230)
        for _ in range(4000):
            prices = [rng.randrange(1, 10**11) for _ in range(8)]
            mark = rng.randrange(1, 5000_000000)
            down, flat = rng.choice((True, False)), rng.choice((True, False))
            costs = tuple((cost(g, 115000, mark, down), cost(g, 85000, mark, down))
                          for g in prices)
            r = Reserve(costs, cost(sorted(prices)[3], 85000, mark, down))
            rival = rng.randrange(1, 2 * max(b for a, b in costs))
            old = rng.randrange(1, rival + max(a for a, b in costs))
            target, cleared, protected = r.strike(rival, old, flat)
            def count(y):
                return sum(y - a > max(rival - b, 0) for a, b in costs)
            self.assertEqual(cleared, count(old))
            self.assertGreaterEqual(count(target), protected)
            self.assertTrue(0 <= old - target <= r.toll)
            if cleared >= 2:
                self.assertTrue(count(target - 1) < protected or old - target == r.toll)
            else:
                self.assertEqual(target, old)

    def test_pip_maximality(self):
        cases = 0
        for row in won() + dataset():
            m = Market.prior(row, 78_000_000, 10)
            a = Anchors.read(m)
            b = offset(a.target_sqrt, 2 * WEI, 2600_000000)
            p = Position(b, b.pool)
            original = Offer(p, m, a)
            history = tuple(g * 10**6 for g in (50, 65, 75, 78, 79, 91, 133, 250))
            q = Tariff.post(original, history)
            for down in (False, True):
                for amount in (50, 150, 500):
                    x = m.amount(down, amount * 10**6)
                    trace = q.audit(down, x)
                    f = trace["new_fee"]
                    self.assertTrue(50 <= trace["old_fee"] <= f <= MAX_FEE)
                    self.assertEqual(q.override(down, x), f | OVERRIDE_FEE_FLAG)
                    if trace["reason"] != "tariff":
                        continue
                    cases += 1
                    self.assertGreaterEqual(p.pool.swap(x, f, down)[0], trace["target"])
                    if f < MAX_FEE:
                        self.assertLess(p.pool.swap(x, f + 1, down)[0], trace["target"])
        self.assertGreater(cases, 0)

    def test_history_permutation_and_grid(self):
        row = dataset()[8]
        m = Market.prior(row, 66_000_000, 10)
        a = Anchors.read(m)
        b = offset(a.target_sqrt, WEI, 1500_000000)
        o = Offer(Position(b, b.pool), m, a)
        past = tuple(range(63_000_000, 71_000_000, 1_000_000))
        q = Tariff.post(o, past)
        s = Tariff.post(replace(o, market=replace(m, steps=50)), past[::-1])
        for down in (False, True):
            x = m.amount(down, 100_000000)
            self.assertEqual(q.audit(down, x), s.audit(down, x))
        with self.assertRaises(ValueError):
            Tariff.post(o, (0,))
