from fractions import Fraction
from random import Random
from unittest import TestCase

from ..continuation.amm import Pool, Q96, sqrt_at_tick
from ..native_grid.centered import offset
from ..native_grid.portfolio import Position
from ..native_grid.replay import won, dataset
from .support import Edge, Support
from .policy import nearest
from .__main__ import evaluate


class SupportTests(TestCase):
    def test_unknown_depth(self):
        rng = Random(11)
        for down in (False, True):
            for _ in range(500):
                t = rng.randrange(-30000, 30000)
                low, high = sqrt_at_tick(t), sqrt_at_tick(t+1)
                s = rng.randrange(low+1, high)
                depth = rng.randrange(10**8, 10**16)
                fee = rng.choice((0, 100, 500, 3000))
                x = rng.randrange(1, depth//500)
                outside = rng.randrange(depth, depth*100)
                p = Pool(s, depth)
                tick = low if down else high
                jump = depth-outside if down else outside-depth
                tape = Pool(s, depth, ((tick, jump),))
                robust = Edge.read("a", p, fee, down)
                plain = Edge.read("a", p, fee, down, None)
                self.assertGreaterEqual(robust.bound(x), tape.swap(x, fee, down)[0])
                self.assertGreaterEqual(robust.bound(x), plain.bound(x))
                self.assertLessEqual(robust.bound(x), robust.rate()*x)
        for d in (False, True):
            self.assertEqual(Edge.read("a", Pool(Q96, 1), 0, d).stop, 0)

    def test_all_integer_splits(self):
        pools = [Pool(sqrt_at_tick(i)+1, 10000) for i in (250, 0, -90, 20, -40)]
        lead, rival, head, tail1, tail2 = pools
        a, b, c, e, f = [Edge.read(str(i), p, 100, True) for i,p in enumerate(pools)]
        g = Support.build((a,b), (c,), (e,f))
        def pay(pool, x):
            return pool.swap(x, 100, True)[0]
        for x in range(1, 21):
            bound = g.certify(x)
            self.assertIsNotNone(bound)
            for i in range(x+1):
                for j in range(x-i+1):
                    cash = pay(head, x-i-j)
                    for k in range(cash+1):
                        value = pay(lead,i)+pay(rival,j)+pay(tail1,k)+pay(tail2,cash-k)
                        self.assertLessEqual(value, bound)
        with self.assertRaises(ValueError):
            Support.build((a,), (b,), (a,))
        with self.assertRaises(ValueError):
            Support.build((a,), (b,))
        self.assertIsNone(Support.build((b,), (a,), (e,)).certify(10))

    def test_slope_boundary(self):
        a = Edge("a", Fraction(40), Fraction(10), None)
        b = Edge("b", Fraction(10), Fraction(10), None)
        s = Support.build((a,b))
        self.assertEqual(s.certify(10), 20)
        self.assertIsNone(s.certify(11))

    def test_full_domain(self):
        book = offset(sqrt_at_tick(-203446), 2*10**18, 3_000_000_000)
        pos = Position(book, book.pool)
        for x, d in ((10**17, True), (16*10**17, True), (100_000_000, False)):
            ys = [pos.pool.swap(x, f, d)[0] for f in range(50, 50001)]
            for slack in (0, 10, (ys[0]-ys[-1])//2, ys[0]-1):
                for shares in (2, 5, 8):
                    y, floor = ys[0], ys[0]-slack
                    f, v = nearest(pos, d, x, 50, y, floor, shares)
                    self.assertEqual(ys[f-50], v)
                    self.assertGreaterEqual(v, floor)
                    self.assertEqual(abs(shares*(y-v)-slack),
                                     min(abs(shares*(y-z)-slack) for z in ys if z >= floor))


class ReplayTests(TestCase):
    def test_wallet_and_labels(self):
        for rows in (won(), dataset(), won()+dataset()):
            r = evaluate(rows)
            self.assertTrue(r["certificate"]["matched_path_dominance"])
            self.assertTrue(r["comparison"]["strict_gross_win"])
            self.assertIsNone(r["comparison"]["strict_net_win"])
            self.assertTrue(r["stress"]["end_usd"]["all_positive_marks"])
            changed = evaluate([dict(t,p60_v3_1bp=1) for t in rows])
            for old, new in zip(r["new_ledger"],changed["new_ledger"],strict=True):
                self.assertEqual(old["cycle"], new["cycle"])
                self.assertEqual(old.get("pricing"), new.get("pricing"))
                audit = old.get("pricing",{}).get("cycle",{})
                if audit.get("rule") == "coalition":
                    self.assertGreaterEqual(audit["final_output"], audit["threshold"])
                    self.assertGreaterEqual(min(audit["growth"]),0)
                    self.assertLessEqual(audit["wins"],audit["prior_wins"])
            self.assertEqual(r["funding"]["checks"],r["decisions"])
