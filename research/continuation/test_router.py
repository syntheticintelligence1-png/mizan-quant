import random
import unittest
from itertools import combinations_with_replacement

from .router import Route, build_book


def exhaustive(total, steps, rivals):
    """Enumerate all monotone cut tuples independently of the suffix solver."""
    grid = [total * i // steps for i in range(steps + 1)]
    venues = sorted(rivals, key=lambda v: v[0])
    for i, start in enumerate(grid):
        choices = []
        for middle in combinations_with_replacement(grid[i:], len(venues) - 1):
            boundaries = (start,) + middle + (total,)
            net, legs = 0, []
            for (name, quote, gas), a, b in zip(venues, boundaries, boundaries[1:]):
                if b == a:
                    continue
                output = quote(b - a)
                if output is None:
                    break
                net += output - gas
                legs.append((name, b - a, output))
            else:
                choices.append((-net, len(legs), tuple(legs)))
        if choices:
            neg_net, _, legs = min(choices)
            yield Route(start, -neg_net, legs)
        else:
            yield Route(start, None, ())


class TestBook(unittest.TestCase):
    def test_exhaustive(self):
        rng = random.Random(619)
        for _ in range(180):
            total, steps = rng.randrange(1, 51), rng.randrange(1, 10)
            venues = []
            for name in "ABC"[:rng.randint(1, 3)]:
                # Arbitrary nonconcave prices and holes in the available sizes.
                table = {i: rng.choice((None, rng.randrange(100), i * 2))
                         for i in range(1, total + 1)}
                venues.append((name, table.__getitem__, rng.randrange(25)))
            rivals = tuple(reversed(venues))
            book = build_book(total, steps, rivals)
            self.assertEqual(book, tuple(exhaustive(total, steps, rivals)))
            for row in book:
                if row.net is not None:
                    self.assertEqual(row.x + sum(t[1] for t in row.legs), total)
                    self.assertEqual(len({t[0] for t in row.legs}), len(row.legs))

    def test_activation_changes_winner(self):
        def output(x):
            return x * (20 - x)

        cheap = build_book(10, 2, (("b", output, 1), ("a", output, 1)))
        self.assertEqual(cheap[0], Route(0, 148, (("a", 5, 75), ("b", 5, 75))))
        # Exactly tied after activation costs. Prefer the single venue.
        tied = build_book(10, 2, (("b", output, 50), ("a", output, 50)))
        self.assertEqual(tied[0], Route(0, 50, (("a", 10, 100),)))
        self.assertEqual(tied[-1], Route(10, 0, ()))

    def test_indivisible_and_capacity(self):
        four = lambda n: 2 * n if n <= 4 else None
        book = build_book(10, 3, (("a", four, 0), ("b", four, 0)))
        self.assertEqual(book[0], Route(0, None, ()))
        self.assertEqual(book[1], Route(3, 14, (("a", 3, 6), ("b", 4, 8))))
        self.assertEqual(book[2], Route(6, 8, (("a", 4, 8),)))

    def test_empty_dust_and_negative(self):
        self.assertEqual(build_book(0, 3, ()), (Route(0, 0, ()),) * 4)
        self.assertEqual(build_book(1, 1, ()), (Route(0, None, ()), Route(1, 0, ())))
        self.assertEqual(build_book(1, 1, (("a", lambda _: 0, 2),))[0].net, -2)

    def test_quotes_cached_even_when_unavailable(self):
        seen = set()

        def quote(x):
            self.assertGreater(x, 0)
            self.assertNotIn(x, seen)
            seen.add(x)
            return None

        n = 10**27 + 7
        book = build_book(n, 20, (("a", quote, 0), ("b", lambda x: 2 * x, 1)))
        self.assertLessEqual(len(seen), 40)
        self.assertEqual(book[0].net, 2 * n - 1)

    def test_bad_inputs(self):
        for args in [(-1, 1, ()), (2, 0, ()), (3.0, 2, ()),
                     (1, 2, (("a", int, -1),)), (1, 2, (("a", int, 0),) * 2),
                     (1, 2, (("a", float, 0),))]:
            with self.assertRaises(ValueError):
                build_book(*args)
