import random
import unittest
from fractions import Fraction
from math import ceil, floor

from scripts.v4_inverse_shadow_replay import swap_exact_in_eth_usdc_v4

from .amm import NoLiquidity, PIP, Pool, Q96, sqrt_at_tick


class TestPool(unittest.TestCase):
    tape = ((Q96, 120), (2 * Q96, 120), (4 * Q96, -240))

    def test_tick_conversion(self):
        for tick, expected in [
            (-887272, 4295128739),
            (-1, 79224201403219477170569942574),
            (0, Q96),
            (1, 79232123823359799118286999568),
            (887272, 1461446703485210103287273052203988822378723970342),
        ]:
            self.assertEqual(sqrt_at_tick(tick), expected)
        for tick in (-887273, 887273, 0.5):
            with self.assertRaises(ValueError):
                sqrt_at_tick(tick)

    def test_canary_fills_4_and_13(self):
        # USDC in, ETH out. These are raw amounts and post-swap Q96 prices.
        for start, liquidity, amount, fee, out, end in [
            (3025758729621617721328123, 24549633709787264, 15024451, 2750,
             10272739418845362, 3025807084155552114751602),
            (3024385706724011744727320, 21955324835690120, 41068500, 256,
             28174821983922680, 3024533868903877490279594),
        ]:
            self.assertEqual(Pool(start, liquidity).swap(amount, fee, False),
                             (out, Pool(end, liquidity)))

    def test_single_band_against_v4_replay(self):
        rng = random.Random(2604)
        for down in (False, True):
            for _ in range(500):
                s = rng.randrange(10**23, 10**31)
                liquidity = rng.randrange(10**12, 10**20)
                amount = rng.randrange(10**18 if down else 10**9)
                fee = rng.randrange(0, 50_001)
                end, out = swap_exact_in_eth_usdc_v4(s, liquidity, amount, fee, down)
                self.assertEqual(Pool(s, liquidity).swap(amount, fee, down),
                                 (out, Pool(end, liquidity)))

    def test_cross_and_reverse_at_boundaries(self):
        start = Pool(Q96, 120, self.tape)
        mid_up = Pool(2 * Q96, 240, self.tape)
        mid_down = Pool(2 * Q96, 120, self.tape, below=True)
        top = Pool(4 * Q96, 0, self.tape)
        bottom = Pool(Q96, 0, self.tape, below=True)
        self.assertEqual(start.swap(120, 0, False), (60, mid_up))
        self.assertEqual(mid_up.swap(60, 0, True), (120, bottom))
        self.assertEqual(bottom.swap(600, 0, False), (120, top))
        self.assertEqual(top.swap(60, 0, True), (480, mid_down))
        self.assertEqual(mid_down.swap(480, 0, False), (60, top))
        self.assertEqual(top.swap(120, 0, True), (600, bottom))

    def test_token0_product_overflow(self):
        # Synthetic curve-only case. The normal rational expression rounds
        # 127 units lower than the reciprocal branch required here.
        pool = Pool((1 << 150) + 1, 1 << 125)
        _, after = pool.swap(1 << 107, 0, True)
        self.assertEqual(after.sqrt, 20769187433837079059222726069715008)

    def test_rounds_fee_per_step(self):
        start = Pool(Q96, 120, self.tape)
        top = Pool(4 * Q96, 0, self.tape)
        # Gross amounts to consume the two bands are 121 and 482.
        self.assertEqual(start.swap(603, 3000, False), (120, top))
        self.assertEqual(start.swap(602, 3000, False)[0], 119)
        self.assertEqual(top.swap(122, 3000, True)[0], 600)
        self.assertLess(top.swap(121, 3000, True)[0], 600)
        self.assertEqual(start.swap(1, 1, False), (0, start))

    def test_zero_liquidity_gap(self):
        tape = ((Q96, 120), (2 * Q96, -120), (3 * Q96, 120), (4 * Q96, -120))
        start = Pool(Q96, 120, tape)
        top = Pool(4 * Q96, 0, tape)
        self.assertEqual(start.swap(240, 0, False), (70, top))
        self.assertEqual(top.swap(70, 0, True), (240, Pool(Q96, 0, tape, below=True)))

    def test_full_ranges_against_rational_reserves(self):
        rng = random.Random(917)
        for _ in range(1000):
            n = rng.randint(2, 10)
            prices = sorted(sqrt_at_tick(t) for t in rng.sample(range(-120000, 120000), n + 1))
            levels = [rng.randrange(10**15) if rng.random() < .9 else 0 for _ in range(n)]
            changes = zip(prices, [0] + levels, levels + [0])
            tape = tuple((s, after - before) for s, before, after in changes)
            fee = rng.randrange(50_001)
            for down in (False, True):
                start = Pool(prices[-1] if down else prices[0], 0, tape, below=not down)
                total = expected = 0
                for a, b, liquidity in zip(prices, prices[1:], levels):
                    token0 = (Fraction(Q96, a) - Fraction(Q96, b)) * liquidity
                    token1 = Fraction(liquidity * (b - a), Q96)
                    net, out = (token0, token1) if down else (token1, token0)
                    total += ceil(Fraction(ceil(net) * PIP, PIP - fee))
                    expected += floor(out)
                self.assertEqual(start.swap(total, fee, down)[0], expected)
                with self.assertRaises(NoLiquidity):
                    start.swap(total + 1, fee, down)

    def test_full_fill_only(self):
        start = Pool(Q96, 120, self.tape)
        with self.assertRaises(NoLiquidity):
            start.swap(601, 0, False)
        self.assertEqual(start.swap(600, 0, False)[0], 120)
        self.assertEqual(start.swap(0, 0, True), (0, start))
        for down in (False, True):
            with self.assertRaises(NoLiquidity):
                Pool(Q96, 0).swap(1, 0, down)
            with self.assertRaises(NoLiquidity):
                Pool(Q96, 1).swap(1 << 120, 0, down)

    def test_invalid_inputs(self):
        for args in [(0, 1), (Q96, -1), (Q96, 1, (), True),
                     (Q96, 1, ((Q96, 2),)), (Q96, 1, ((Q96, 0), (Q96, 0))),
                     (Q96, 1, ((2 * Q96, -2),)), (Q96, 1, ((2 * Q96, 1 << 127),))]:
            with self.assertRaises(ValueError):
                Pool(*args)
        for args in [(-1, 0, False), (1, PIP, False), (1, -1, True), (1, 0, "yes")]:
            with self.assertRaises(ValueError):
                Pool(Q96, 1).swap(*args)
