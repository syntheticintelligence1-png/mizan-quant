from fractions import Fraction
import unittest

from .comparison import budget
from .replay import SCALE


def stats(mark, end, volume):
    return {"exact": dict(markout=mark, end=end, volume_micro=volume, denominator=SCALE)}


class TestBudget(unittest.TestCase):
    def test_all_three_requirements_are_strict(self):
        for x, y, expected in (
            ((10, 13, 3), (4, 2, 2), 4),
            ((10, 5, 2), (4, 2, 2), 3),
            ((10, 12, 3), (4, 2, 4), 6),
            ((10, 12, 5), (4, 2, 2), 0),
            ((10, 12, 6), (4, 2, 2), -2),
            ((10, 12, 5), (4, 2, 3), Fraction(10, 3)),
        ):
            limit = budget(stats(*x), stats(*y))
            self.assertEqual(limit, expected)
            for cost in (limit - 1, limit, limit + 1):
                passes = (x[0] - cost > y[0] and x[1] - cost > y[1] and
                          (x[0] - cost) * y[2] > y[0] * x[2])
                self.assertEqual(passes, cost < limit)

    def test_zero_volume_and_baseline_charge(self):
        self.assertIsNone(budget(stats(0, 1, 0), stats(1, 1, 1)))
        self.assertEqual(budget(stats(10, 13, 3), stats(4, 2, 2), 2), 7)
        with self.assertRaises(ValueError):
            budget(stats(10, 13, 3), stats(4, 2, 2), -1)
