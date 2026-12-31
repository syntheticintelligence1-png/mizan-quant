import random
import unittest

from ..continuation.amm import NoLiquidity, PIP, Pool, Q96
from .inverse import max_fee, required_net
from .portfolio import Position
from .schedule import whole_path_ceiling


def oracle(pool, amount, goal, down):
    """As fees rise, orders pass from excess input to success to shortfall."""
    lo, hi, best = -1, PIP, -1
    while hi - lo > 1:
        fee = (lo + hi) // 2
        try:
            out, _ = pool.swap(amount, fee, down)
        except NoLiquidity:
            lo = fee
            continue
        if out >= goal:
            lo = best = fee
        else:
            hi = fee
    return best


class TestInverse(unittest.TestCase):
    def test_single_step_exhaustive_net_and_binary_fee(self):
        for down in (False, True):
            for s in (Q96 // 2, Q96, 2 * Q96):
                p = Pool(s, 83)
                outputs = [p.swap(x, 0, down)[0] for x in range(41)]
                for goal in range(outputs[-1] + 1):
                    first = next(i for i, out in enumerate(outputs) if out >= goal)
                    self.assertEqual(required_net(s, 83, goal, down), first)
                    if goal:
                        self.assertEqual(max_fee(s, 83, 40, goal, down),
                                         oracle(p, 40, goal, down))
                self.assertEqual(max_fee(s, 83, 40, outputs[-1] + 1, down), -1)
            self.assertIsNone(required_net(Q96, 83, 83, down))

    def test_reciprocal_overflow_inverse(self):
        p = Pool((1 << 150) + 1, 1 << 125)
        goal = p.swap(1 << 107, 0, True)[0]
        need = required_net(p.sqrt, p.liquidity, goal, True)
        self.assertGreaterEqual(p.swap(need, 0, True)[0], goal)
        self.assertLess(p.swap(need - 1, 0, True)[0], goal)

    def test_two_active_steps_round_separately(self):
        for down, goal in ((True, 996482), (False, 996440)):
            p = Position.place(0, (2_000_000, 3_000_000))
            _, p = p.settle(440_000, 0, not down)
            # The pooled net cost is 996487, suggesting 3513 pips on 1M.
            # The prefix and suffix each round their required gross input up.
            self.assertEqual(p.pool.swap(1_000_000, 3513, down)[0], goal - 1)
            self.assertEqual(p.pool.swap(1_000_000, 3512, down)[0], goal)
            self.assertEqual(whole_path_ceiling(p, 1_000_000, goal, down), 3512)
            rng = random.Random(817)
            for _ in range(80):
                amount = rng.randrange(1, 4_000_000)
                target = rng.randrange(1, amount + 1)
                self.assertEqual(whole_path_ceiling(p, amount, target, down),
                                 oracle(p.pool, amount, target, down))

    def test_last_pip_must_fit_entire_input(self):
        p = Position.place(-203450, (1750000000000000000, 2600000000))
        for down in (False, True):
            cap = p.book.cap(501, down)
            goal = p.pool.swap(cap, 501, down)[0]
            self.assertEqual(whole_path_ceiling(p, cap, goal, down), 501)
            self.assertEqual(whole_path_ceiling(p, cap, goal + 1, down), -1)
            with self.assertRaises(NoLiquidity):
                p.pool.swap(cap + 1, 501, down)
            self.assertLess(p.pool.swap(cap + 1, 502, down)[0], goal)
            self.assertEqual(whole_path_ceiling(p, cap + 1, goal, down), -1)
