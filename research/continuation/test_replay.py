from itertools import groupby
import unittest

from .ceiling import ceiling
from .frontier import Flow, WEI, ZERO
from .indexed import Indexed, reserve
from .replay import Market, dataset, replay


class TestReplay(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.rows = dataset()
        cls.first = [next(g) for _, g in groupby(
            sorted(cls.rows, key=lambda r: (r["blk"], r["tx_index"])), key=lambda r: r["blk"])]

    def test_post_cannot_read_the_order(self):
        prefix = self.first[:9]
        row = self.first[9]
        changed = dict(row, side="BUY_ETH", eff_gas_price_gwei=12,
                       parent_vol_usd=1950, p60_v3_1bp=42)
        for margin in (None, 0):
            a, b = (replay(prefix + [r], direct_margin=margin, realized_gas=True)["ledger"][-1]
                    for r in (row, changed))
            self.assertNotEqual(a["taker_gas_wei"], b["taker_gas_wei"])
            self.assertNotEqual(a["input_proxy"], b["input_proxy"])
            self.assertEqual(a["gas_wei"], b["gas_wei"])
            for h in ("1", "2"):
                self.assertEqual(a[h]["posted"], b[h]["posted"])
                self.assertEqual(a[h]["expected_usd"], b[h]["expected_usd"])

    def test_indexed_quote_uses_own_size_and_respects_funding(self):
        m = Market.prior(self.first[8], 100_000_000, 10)
        x = 200_000_000
        q = Indexed(m, reserve(m.mark, False, x), 1_000)
        outside = m.raw_book(False, x)
        expected = (outside.routes[0].net + outside.cost + 1 +
                    (1_000 * WEI + m.mark - 1) // m.mark)
        self.assertEqual(q.output(False, x), expected)
        self.assertIsNone(Indexed(m, ZERO).output(False, x))
        self.assertIsNone(Indexed(m, Flow(expected - 1, 0), 1_000).output(False, x))
        # At 100 USDC even a fully funded LP must reject on the mark floor.
        self.assertIsNone(q.output(False, x // 2))
        for n in (1, 2, 5):
            b = m.raw_book(False, n*x)
            self.assertIn(x, [r.x for r in b.routes])
            d = q.route(False, b, cap=x)
            self.assertTrue(q.wallet.after(d).funds(ZERO))
            self.assertGreaterEqual(d.gain(m.mark), 0)
            if d != ZERO:
                self.assertEqual(-d.eth, q.output(False, d.cash))

    def test_block_26616571_separates_the_two_mechanisms(self):
        row = self.first[8]
        self.assertEqual(row["blk"], 26616571)
        m = Market.prior(row, 123_800_000, 10)
        b = m.raw_book(False, 249_899_200)
        self.assertEqual(ceiling(m.pool, False, b, m.mark).fill, ZERO)
        minimum = b.routes[0].net + b.cost + 1
        native, _ = m.pool.swap(249_899_200, 50, False)
        self.assertEqual(native, 170_619_798_070_114_358)
        self.assertLess(native, minimum)
        quote = Indexed(m, reserve(m.mark, False, 250_000_000))
        d = quote.route(False, b, cap=250_000_000)
        self.assertEqual(d, Flow(-170_645_019_567_479_442, 249_899_200))
        self.assertEqual(-d.eth, minimum)
        self.assertGreater(d.gain(m.mark), 0)

    def test_full_record_and_capital_coverage(self):
        r = replay(reversed(self.rows))
        self.assertEqual((r["input_rows"], r["distinct_blocks"], r["decisions"]), (40, 38, 30))
        self.assertEqual(len(r["capital_bands"]), 30)
        self.assertEqual(sum(r["capital_counts"].values()), 2_600_000_001)
        start = 0
        for b in r["capital_bands"]:
            self.assertEqual(start, b["from_total_micro_usd"])
            start = b["through_total_micro_usd"] + 2
        self.assertEqual(start, 5_200_000_002)
        self.assertEqual(r["policies"]["2"]["fills"], 4)
        self.assertEqual(r["policies"]["2"]["execution_at_pretrade_marks_usd"], 0.037223)
        self.assertEqual(r["different_posts"], 0)
        self.assertEqual(r["ex_post_spot_bound"]["fee_bounded_usd"], 0.159841)
        self.assertEqual(r["direct_output_by_margin_micros"]["0"]["fills"], 23)

    def test_direct_frontier_and_gas_stress(self):
        r = replay(self.rows, direct_margin=0, realized_gas=True)
        self.assertEqual(r["policies"]["2"]["fills"], 9)
        self.assertEqual(r["policies"]["2"]["execution_at_pretrade_marks_usd"], 0.20333973)
        self.assertEqual(r["capital_counts"]["equal"], 2_600_000_001)
        for row in r["ledger"]:
            self.assertTrue(Flow(**row["2"]["wallet"]).funds(ZERO))
