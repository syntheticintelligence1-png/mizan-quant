from itertools import product
from random import Random
from unittest import TestCase

from ..continuation.amm import sqrt_at_tick
from ..continuation.frontier import WEI
from ..native_grid.centered import offset
from ..native_grid.portfolio import Position
from ..native_grid.replay import won, dataset
from .__main__ import evaluate
from .policy import peak, score, bargain
from .stress import bound


class ProductTests(TestCase):
    def test_integer_peak(self):
        random = Random(320)
        for _ in range(1000):
            budgets = tuple(random.randint(1, 400) for _ in range(random.randint(1, 8)))
            self.assertEqual(peak(budgets), max(range(min(budgets)), key=lambda x: score(x, budgets)))
        for bad in ((), (2, 0), (-1,), (True,), (1.2,)):
            with self.assertRaises(ValueError):
                peak(bad)

    def test_full_fee_domain(self):
        book = offset(sqrt_at_tick(-203446), 2*WEI, 3_000_000_000)
        pos = Position(book, book.pool)
        # Plateau, skipped raw outputs, and a seam crossing. For each path
        # compare the inverse to all 49,951 fees with several utility curves.
        reverse = pos.settle(16*WEI//10, 500, True)[1]
        for p, down, x in ((pos, True, 20000*10**9), (pos, True, 16*WEI//10),
                           (pos, False, 100_000_000), (reverse, False, 2_350_000_000)):
            outputs = [p.pool.swap(x, f, down)[0] for f in range(50, 50001)]
            self.assertTrue(all(a >= b for a, b in zip(outputs, outputs[1:])))
            width = outputs[0] - outputs[-1]
            for budgets in ((1,), (2, 11), (width+2, width+7),
                            (width//3+1, width+1, 2*width+17), (10**37,)):
                expected = 50+max(range(len(outputs)), key=lambda i:
                                  score(outputs[0]-outputs[i], budgets))
                self.assertEqual(bargain(p, down, x, 50, budgets), expected)
            self.assertEqual(bargain(p, down, x, 50000, (100,)), 50000)

    def test_sharp_bound(self):
        terms = (99, -27, 42, -36)
        r = bound(0, terms, 1)
        self.assertEqual(min(sum(x*m for x, m in zip(terms, marks))
                             for marks in product((1, 3), repeat=4)),
                         2*r["center"]-r["slope"])
        self.assertFalse(r["all_positive_marks"])
        self.assertFalse(bound(0, [0], 1)["all_positive_marks"])
        self.assertTrue(bound(1, [0], 1)["all_positive_marks"])


class ReplayTests(TestCase):
    @classmethod
    def setUpClass(cls):
        cls.rows = (won(), dataset(), won()+dataset())
        cls.main = [evaluate(t) for t in cls.rows]

    def test_two_assets_every_prefix(self):
        for proxy, n in product((False, True), (10, 20, 50)):
            for i, rows in enumerate(self.rows):
                r = self.main[i] if n == 10 and not proxy else evaluate(rows, n, proxy)
                self.assertTrue(r["certificate"]["matched_path_dominance"])
                self.assertEqual(r["before"]["exact"]["taker_activation"],
                                 r["after"]["exact"]["taker_activation"])
                self.assertTrue(r["comparison"]["strict_gross_win"])
                self.assertIsNone(r["comparison"]["strict_net_win"])
                self.assertEqual(r["funding"]["checks"], r["decisions"])
                self.assertTrue(all(x["strict_half_price_to_one_and_half"]
                                    for x in r["stress"].values()))
                self.assertTrue(r["stress"]["end_usd"]["all_positive_marks"])
                for row in r["new_ledger"]:
                    trace = row.get("pricing", {}).get("cycle", {})
                    if "budgets" not in trace:
                        continue
                    self.assertGreater(score(trace["reference_retained"], trace["budgets"]), 0)
                    self.assertGreater(trace["new_fee"], trace["prior_fee"])
                    self.assertGreaterEqual(min(trace["collectible_improvement"]), 0)
                    allowed = int(row["cycle"]["fill"].eth > 0)
                    self.assertGreaterEqual(trace["preserved"], trace["cleared"]-allowed)

    def test_fee_changes(self):
        for r, expected in zip(self.main, [[(17015, 17027)], [(1447, 1449)],
                                           [(265, 268), (17007, 17019)]], strict=True):
            fees = [(a["cycle"]["fee"], b["cycle"]["fee"]) for a, b in
                    zip(r["old_ledger"], r["new_ledger"], strict=True)]
            self.assertEqual([(a, b) for a, b in fees if a != b], expected)

    def test_post_label_and_history(self):
        for rows, ref in zip(self.rows, self.main, strict=True):
            reset = evaluate([dict(v, p60_v3_1bp=1) for v in rows])
            self.assertEqual(reset["stress"], ref["stress"])
            self.assertNotEqual(reset["after"]["exact"]["markout"], ref["after"]["exact"]["markout"])
            last = ref["new_ledger"][-1]["block"]
            shorter = evaluate([v for v in rows if v["blk"] < last])
            self.assertEqual(shorter["new_ledger"], ref["new_ledger"][:-1])
            for a, b in zip(reset["new_ledger"], ref["new_ledger"], strict=True):
                self.assertEqual(a["cycle"], b["cycle"])
                self.assertEqual(a.get("pricing"), b.get("pricing"))

    def test_activation_limit(self):
        for rows, r in zip(self.rows, self.main, strict=True):
            limit = r["after_gas"]["max_extra_units_same_path"]

            def path(report):
                return [x["cycle"]["fill"] for x in report["new_ledger"]]

            self.assertEqual(path(r), path(evaluate(rows, extra=limit)))
            self.assertNotEqual(path(r), path(evaluate(rows, extra=limit+1)))

    def test_coarse_grid(self):
        self.assertTrue(evaluate(self.rows[-1], 4)["certificate"]["matched_path_dominance"])
        tie = evaluate(self.rows[1], 4)
        self.assertEqual(tie["before"], tie["after"])
        self.assertFalse(tie["comparison"]["strict_gross_win"])
