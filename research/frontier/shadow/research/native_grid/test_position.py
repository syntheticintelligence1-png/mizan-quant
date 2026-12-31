import random
import unittest
from math import ceil, floor

from ..continuation.amm import NoLiquidity, sqrt_at_tick
from ..continuation.frontier import Flow, WEI, ZERO
from .centered import align, offset
from .geometry import MAX_DELTA
from .portfolio import Position
from .test_geometry import reserves


class TestPosition(unittest.TestCase):
    def test_interior_mint_at_exact_price(self):
        rng = random.Random(713)
        sides = set()
        for _ in range(200):
            lo = rng.randrange(-22400, -18000) * 10
            s = rng.randrange(sqrt_at_tick(lo) + 1, sqrt_at_tick(lo + 10))
            original = Flow(rng.randrange(1, 5*WEI), rng.randrange(1, 10**10))
            b = offset(s, *original)
            sides.add(b.tick - lo)
            self.assertEqual(align(s), lo)
            self.assertEqual(b.pool.sqrt, s)
            self.assertEqual(b.mint, reserves(b.tick, s, b.bid, b.ask, ceil))
            self.assertEqual(b.burn(s), reserves(b.tick, s, b.bid, b.ask, floor))
            self.assertEqual(Flow(*b.idle).after(Flow(*b.mint)), original)
            # The binding cell cannot receive one more unit of liquidity.
            candidate = reserves(b.tick, s, b.bid + (b.tick > lo), b.ask + (b.tick == lo), ceil)
            self.assertFalse(original.funds(Flow(*candidate)))
        self.assertEqual(sides, {0, 10})

    def test_single_wall_matches_independent_quote(self):
        p = Position.place(-203450, (WEI, 1_500_000_000))
        for down in (False, True):
            for fee in (0, 50, 2000, 50000):
                cap = p.book.cap(fee, down)
                for x in (1, cap // 2, cap):
                    q = p.book.quote(x, fee, down)
                    y, next_p = p.settle(x, fee, down)
                    self.assertEqual((y, next_p.withdrawable()), (q.out, q.after))
                with self.assertRaises(NoLiquidity):
                    p.settle(cap + 1, fee, down)

    def test_cross_and_reverse_conservation(self):
        s = sqrt_at_tick(-203446)
        original = Flow(2 * WEI, 3_000_000_000)
        b = offset(s, *original)
        p = Position(b, b.pool)
        custody = original
        for i in range(50):
            down = i % 2 == 0
            x = 16 * WEI // 10 if down else 2_350_000_000
            out, p = p.settle(x, 500 + i, down)
            custody = custody.after(Flow(x, -out) if down else Flow(-out, x))
            self.assertTrue(custody.funds(p.withdrawable()))
            self.assertTrue(p.withdrawable().funds(ZERO))
            self.assertEqual(b.burn(p.pool.sqrt),
                             reserves(b.tick, p.pool.sqrt, b.bid, b.ask, floor))
        self.assertTrue(all(g > 0 for g in p.growth))

    def test_bad_wallet_or_price(self):
        for v in (-1, MAX_DELTA + 1, 1.1):
            with self.assertRaises(ValueError):
                offset(sqrt_at_tick(5), v, 50)
        with self.assertRaises(NoLiquidity):
            offset(sqrt_at_tick(5), 0, 0)
        with self.assertRaises(ValueError):
            align(1)
