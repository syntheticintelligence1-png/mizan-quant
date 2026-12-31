import random
import unittest
from itertools import product

from .sweep import Label, intersect, pareto


def nondominated(labels):
    """Independent quadratic oracle, including ties on either resource."""
    points = set(labels)
    return tuple(sorted(p for p in points if not any(
        q != p and q.eth <= p.eth and q.cash <= p.cash and q.score >= p.score
        for q in points
    )))


def exhaustive(branches):
    """One feasible choice per branch, all funded by the same balances."""
    return nondominated(
        Label(max((p.eth for p in choices), default=0),
              max((p.cash for p in choices), default=0),
              sum(p.score for p in choices))
        for choices in product(*branches)
    )


class TestSweep(unittest.TestCase):
    def test_pareto_against_pairwise_dominance(self):
        rng = random.Random(431)
        self.assertEqual(pareto([]), ())
        for _ in range(200):
            labels = [Label(rng.randrange(9), rng.randrange(9), rng.randint(-6, 3))
                      for _ in range(rng.randint(1, 60))]
            self.assertEqual(pareto(labels + labels[:3]), nondominated(labels))

    def test_empty_product_and_infeasible_branch(self):
        self.assertEqual(intersect([]), (Label(0, 0, 0),))
        self.assertEqual(intersect([[Label(0, 0, 7)], []]), ())

    def test_exhaustive_cartesian(self):
        rng = random.Random(947)
        for trial in range(400):
            branches = [[Label(rng.randrange(5), rng.randrange(5), rng.randint(-4, 4))
                         for _ in range(rng.randint(1, 4))]
                        for _ in range(rng.randint(1, 5))]
            with self.subTest(trial=trial):
                self.assertEqual(intersect(branches), exhaustive(branches))

    def test_zero_negative_duplicate_and_shared_breakpoints(self):
        # At ETH=1, the new zero erases a negative step and an equal zero.
        # Other branches still need the erased cash keys at this same ETH.
        branches = [
            [Label(0, 2, -2), Label(0, 4, 0), Label(0, 5, 3),
             Label(1, 0, 0), Label(1, 0, 0), Label(1, 0, -1)],
            [Label(0, 2, -3), Label(0, 4, -1), Label(1, 0, -4)],
            [Label(0, 0, 0), Label(0, 0, 0)],
        ]
        expected = (Label(0, 2, -5), Label(0, 4, -1), Label(0, 5, 2),
                    Label(1, 0, -4), Label(1, 2, -3))
        self.assertEqual(exhaustive(branches), expected)
        self.assertEqual(intersect(branches), expected)
        self.assertEqual(intersect(reversed(b) for b in reversed(branches)), expected)

    def test_exact_integer_cancellation(self):
        n = 10**30
        branches = [[Label(n, n, -n), Label(n, n + 1, -n + 1)],
                    [Label(n, n, n - 1), Label(n + 1, n, n)]]
        expected = (Label(n, n, -1), Label(n, n + 1, 0),
                    Label(n + 1, n, 0), Label(n + 1, n + 1, 1))
        self.assertEqual(intersect(branches), expected)
        self.assertEqual(pareto(expected), expected)

    def test_many_branches(self):
        # 2**128 policies. Each extra unit of either asset removes exactly
        # one loss, so every point of the 65 x 65 balance grid must survive.
        n = 64
        branches = [(Label(0, 0, -1), Label(x, y, 0))
                    for i in range(1, n + 1) for x, y in ((i, 0), (0, i))]
        self.assertEqual(intersect(branches), tuple(
            Label(x, y, x + y - 2 * n)
            for x in range(n + 1) for y in range(n + 1)
        ))
