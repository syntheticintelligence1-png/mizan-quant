import random
import unittest

from ..continuation.frontier import Flow, ZERO
from .cycle import Cycle, risk_cost
from ..native_grid.schedule import Anchors


class TestCycle(unittest.TestCase):
    def test_partial_cross_then_release(self):
        long = Cycle().settle(Flow(10, -101))
        partial = long.settle(Flow(-4, 50))
        # Floor the negative signed basis of -40.4 to -41.
        self.assertEqual((partial.basis, partial.locked), (-60, 9))
        self.assertEqual(partial.roll(ZERO, 1).available, 0)
        short = partial.settle(Flow(-9, 100))
        self.assertEqual((short.eth, short.basis), (-3, 34))
        self.assertEqual((short.locked, short.pending, short.available), (0, 15, 0))
        burned = short.roll(Flow(-1, -1), 123456)
        self.assertEqual(burned.available, 13)
        self.assertEqual(burned.roll(ZERO, 1), burned)
        paying = burned.settle(Flow(-3, 30), 13)
        self.assertEqual(paying.available, 0)
        self.assertEqual(paying.cash, 79)
        with self.assertRaises(ValueError):
            paying.settle(Flow(-1, 9), 1)

    def test_loss_is_immediate_and_recovery_is_delayed(self):
        c = Cycle().settle(Flow(-7, 70)).settle(Flow(7, -55)).roll(ZERO, 1)
        self.assertEqual(c.available, 15)
        c = c.settle(Flow(10, -70)).settle(Flow(-5, 30))
        self.assertEqual(c.available, 10)
        c = c.settle(Flow(-5, 50))
        self.assertEqual(c.available, 15)
        self.assertEqual(c.roll(ZERO, 1).available, 25)

    def test_stress_rounds_against_maker(self):
        a = Anchors(1500 * 10**8, 1500 * 10**8, 1490 * 10**8, 1510 * 10**8, 1)
        self.assertEqual(risk_cost(Flow(10**18 - 1, -1500_000000), a), 20_000001)
        self.assertEqual(risk_cost(Flow(-10**18 - 1, 1500_000000), a), 20_000001)

    def test_conservation_and_no_double_spend(self):
        rng = random.Random(912)
        c, total = Cycle(), ZERO
        for _ in range(10000):
            if rng.randrange(4) == 0:
                c = c.roll(Flow(-1, -1), 1500 * 10**8)
                self.assertEqual(c.pending, 0)
            q = rng.randint(-17, 17)
            d = Flow(q, -q*rng.randint(10, 19))
            total = total.after(d)
            charge = rng.randint(0, c.available) if q*c.eth > 0 else 0
            before = c
            c = c.settle(d, charge)
            self.assertEqual((c.eth, c.cash), total)
            self.assertEqual(c.spent - before.spent, charge)
            self.assertGreaterEqual(c.available, 0)
            if q*before.eth > 0:
                self.assertEqual(before.available - c.available, charge)
            if not c.eth:
                self.assertEqual((c.basis, c.locked), (0, 0))
            if c.eth:
                with self.assertRaises(ValueError):
                    c.settle(Flow(c.eth, 0), c.available + 1)

    def test_bad_debits(self):
        c = Cycle(released=2, eth=5, basis=-20)
        for cost in (-1, 0.5, 3, True):
            with self.assertRaises(ValueError):
                c.settle(Flow(1, -4), cost)
        with self.assertRaises(ValueError):
            c.settle(Flow(-5, 20), 1)
        with self.assertRaises(ValueError):
            c.roll(Flow(0, 1), 1)
