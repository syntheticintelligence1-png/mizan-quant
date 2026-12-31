import random
import unittest
from fractions import Fraction
from math import ceil, floor

from ..continuation.amm import NoLiquidity, PIP, Q96, sqrt_at_tick
from .geometry import fund


def reserves(tick, price, bid, ask, rounding):
    """Independent position amounts in rational square-root price units."""
    x = Fraction(price, Q96)
    eth = usdc = 0
    for t, liquidity in ((tick - 10, bid), (tick, ask)):
        low, high = (Fraction(sqrt_at_tick(i), Q96) for i in (t, t + 10))
        end = min(high, max(low, x))
        eth += rounding(liquidity * (1 / end - 1 / high))
        usdc += rounding(liquidity * (end - low))
    return eth, usdc


class TestGeometry(unittest.TestCase):
    def setUp(self):
        self.book = fund(-203450, 175 * 10**16, 2600 * 10**6)

    def test_idle_and_burn_without_trading(self):
        b = self.book
        self.assertEqual((b.bid, b.ask), (136073438710638319, 133831573147113041))
        self.assertEqual(b.idle, (10, 0))
        q = b.quote(0, 500, True)
        self.assertEqual(q.dust, (1, 1))
        self.assertEqual(q.burn, (1749999999999999989, 2599999999))
        self.assertEqual((q.gross_fee, q.earned_fee), (0, 0))

    def test_full_fill_edges(self):
        b = self.book
        for down, cap, out in [(True, 1781095324571174686, 2599999999),
                               (False, 2559722637, 1749999999999999989)]:
            self.assertEqual(b.cap(500, down), cap)
            q = b.quote(cap, 500, down)
            self.assertEqual(q.pool.sqrt, sqrt_at_tick(b.tick + (-10 if down else 10)))
            self.assertEqual((q.out, q.pool.liquidity), (out, 0))
            self.assertEqual(q.burn[int(down)], 0)
            self.assertEqual(q.gross_fee - q.earned_fee, 1)
            self.assertGreater(b.quote(cap - 1, 500, down).pool.liquidity, 0)
            with self.assertRaises(NoLiquidity):
                b.quote(cap + 1, 500, down)
            with self.assertRaises(NoLiquidity):
                b.pool.swap(cap + 1, 500, down)

    def test_seeded_funding_and_custody(self):
        rng = random.Random(113)
        for _ in range(150):
            t = rng.randint(-23500, -17500) * 10
            b = fund(t, rng.randrange(10**20), rng.randrange(10**11))
            s = b.pool.sqrt
            self.assertEqual(b.mint, reserves(t, s, b.bid, b.ask, ceil))
            self.assertGreater(reserves(t, s, b.bid + 1, b.ask, ceil)[1], b.before[1])
            self.assertGreater(reserves(t, s, b.bid, b.ask + 1, ceil)[0], b.before[0])
            for down in (True, False):
                fee = rng.choice([0, 1, 500, 50_000, PIP - 1])
                cap = b.cap(fee, down)
                side = b.bid if down else b.ask
                for n in (0, cap, rng.randrange(cap + 1)):
                    q = b.quote(n, fee, down)
                    self.assertEqual(q.burn, reserves(t, q.pool.sqrt, b.bid, b.ask, floor))
                    charge = ceil(Fraction(n * fee, PIP))
                    growth = floor(Fraction(charge << 128, side))
                    collectible = (growth * side) >> 128
                    self.assertEqual((q.gross_fee, q.growth_x128, q.earned_fee),
                                     (charge, growth, collectible))
                    flow = (n, -q.out) if down else (-q.out, n)
                    for i in (0, 1):
                        earned = collectible if i != down else 0
                        self.assertEqual(q.after[i], b.idle[i] + q.burn[i] + earned)
                        self.assertEqual(q.after[i] + q.dust[i], b.before[i] + flow[i])
                        self.assertGreaterEqual(min(q.after[i], q.dust[i]), 0)

    def test_empty_side_and_fee_dust(self):
        for down in (True, False):
            b = fund(-203450, 10**18 if down else 0, 0 if down else 10**9)
            self.assertEqual(b.cap(0, down), 0)
            with self.assertRaises(NoLiquidity):
                b.quote(1, 0, down)
            q = b.quote(1, 500, not down)
            self.assertEqual((q.out, q.gross_fee, q.earned_fee), (0, 1, 0))
        self.assertEqual(fund(0, 0, 0).quote(0, 0, True).after, (0, 0))

    def test_reject_invalid_geometry_and_orders(self):
        for args in [(1, 2, 3), (-887270, 1, 1), (0, -1, 1), (0, 0.5, 1),
                     (0, 5 * 10**29, 5 * 10**29)]:
            with self.assertRaises(ValueError):
                fund(*args)
        for args in [(-1, 0, True), (1, PIP, False), (1, 0, 1)]:
            with self.assertRaises(ValueError):
                self.book.quote(*args)
