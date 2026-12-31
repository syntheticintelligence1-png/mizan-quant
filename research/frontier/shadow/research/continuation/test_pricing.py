import random
import unittest

from .amm import Pool, Q96
from .ceiling import ceiling
from .frontier import WEI, ZERO
from .pricing import Book, Offer, cells, settle, side_menu
from .router import Route


def outputs(pool, book, buy, fee, cap):
    scores = [(0, 0)]
    for r in book.routes:
        if r.net is None or r.x > cap:
            continue
        net = r.net + (pool.swap(r.x, fee, buy)[0] - book.cost if r.x else 0)
        scores.append((net, -r.x))
    return -max(scores)[1]


class TestPricing(unittest.TestCase):
    def test_every_pip(self):
        # Full production search width. Include both endpoints,
        # a half-order split and a skip.
        p = Pool(Q96, 10**16)
        b = Book((Route(0, 999_500, ()), Route(500_000, 499_890, ()),
                  Route(1_000_000, 0, ())), 11)
        result = cells(p, True, (b,), 1_000_000)
        self.assertGreater(len(result), 1)
        expected = [outputs(p, b, True, f, 1_000_000) for f in range(50, 50001)]
        self.assertEqual([x.inputs[0] for x in result for _ in range(x.low, x.high+1)],
                         expected)

    def test_interval_endpoints_and_reserve(self):
        rng = random.Random(149)
        for buy in (False, True):
            p = Pool(Q96, 10**13)
            for _ in range(12):
                books = tuple(Book(tuple(
                    Route(x, 1_000_000 - x - rng.randrange(190), ())
                    for x in range(0, 1_000_001, 200_000)), rng.randrange(40))
                              for _ in range(3))
                cover = cells(p, buy, books, 800_000, 50, 160)
                menu = side_menu(p, buy, books, [800_000], 50, 160)
                self.assertEqual((cover[0].low, cover[-1].high), (50, 160))
                for a, b in zip(cover, cover[1:]):
                    self.assertEqual(a.high + 1, b.low)
                    self.assertNotEqual(a.inputs, b.inputs)
                for c in cover:
                    alternatives = [s for s in menu if (s.offer is None if not any(c.inputs)
                                    else s.offer == Offer(c.high, 800_000))]
                    self.assertEqual(len(alternatives), 1)
                    s = alternatives[0]
                    for f in range(c.low, c.high + 1):
                        for b, x, d in zip(books, c.inputs, s.flows):
                            self.assertEqual(outputs(p, b, buy, f, 800_000), x)
                            old = settle(p, buy, b, Offer(f, 800_000))
                            self.assertTrue(d.funds(old))
                            self.assertTrue(s.reserve.after(d).funds(ZERO))

    def test_bound_against_every_cut_and_fee(self):
        rng = random.Random(899)
        p = Pool(Q96, 10**11)
        for buy in (True, False):
            for _ in range(30):
                b = Book(tuple(Route(x, 1_000_000 - x - rng.randrange(280), ())
                               for x in (0, 300_000, 550_000, 1_000_000)), 20)
                cert = ceiling(p, buy, b, WEI, 50, 90)
                possible = [0]
                for r in b.routes[1:]:
                    for fee in range(50, 91):
                        out = p.swap(r.x, fee, buy)[0]
                        if r.net + out - b.cost > b.routes[0].net:
                            possible.append((r.x - out) * WEI)
                self.assertEqual(cert.fill.gain(WEI), max(possible))
                self.assertGreaterEqual(cert.relaxed_gain, max(possible))

    def test_equal_output_goes_to_rival(self):
        p = Pool(Q96, 10**15)
        x = 10**6
        outside = p.swap(x, 50, True)[0] - 7
        b = Book((Route(0, outside, ()), Route(x, 0, ())), 7)
        self.assertEqual(settle(p, True, b, Offer(50, x)), ZERO)
        self.assertEqual(ceiling(p, True, b, WEI).fill, ZERO)
        with self.assertRaises(ValueError):
            cells(Pool(Q96, 10, ((Q96, 1),)), True, (b,), x)
