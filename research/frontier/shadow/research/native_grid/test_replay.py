from dataclasses import replace
from itertools import groupby
import unittest

from ..continuation.frontier import Flow, WEI, ZERO
from ..continuation.replay import Market, dataset, replay
from .centered import offset
from .inverse import MAX_FEE, MIN_FEE, OVERRIDE_FEE_FLAG, floor_fee, price_x8
from .portfolio import Position
from .schedule import Anchors, Schedule
from .replay import CANDIDATE, CONTROL, DIRECT, NATIVE, simulate, won


class TestReplay(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.w, cls.u = won(), dataset()
        cls.first = [next(g) for _, g in groupby(sorted(cls.u, key=lambda r: (
            r["blk"], r["tx_index"])), key=lambda r: r["blk"])]

    def test_reference_solver_matches_branch(self):
        # Unwon sizes use the branch's exact proxy. Check each posted action
        # and actual fill with both settlement modes, including an active fill.
        rows = self.first[:17]
        new = simulate(rows)
        for name, margin in ((NATIVE, None), (DIRECT, 0)):
            old = replay(rows, realized_gas=True, direct_margin=margin)
            for r, s in zip(new["ledger"], old["ledger"], strict=True):
                self.assertEqual(r[name]["posted"], s["2"]["posted"])
                self.assertEqual(r[name]["fill"], Flow(**s["2"]["delta"]))
                self.assertEqual(r[name]["wallet"], Flow(**s["2"]["wallet"]))

    def test_no_label_leakage_and_prefix(self):
        normal = simulate(self.u, controls=False)
        changed = simulate([dict(r, p60_v3_1bp=42) for r in self.u], controls=False)
        for r, s in zip(normal["ledger"], changed["ledger"], strict=True):
            self.assertEqual(r[CANDIDATE], s[CANDIDATE])
        self.assertNotEqual(normal["metrics"][CANDIDATE]["trade_markout_usd"],
                            changed["metrics"][CANDIDATE]["trade_markout_usd"])
        prefix = simulate(self.first[:13], controls=False)
        self.assertEqual(prefix["ledger"], normal["ledger"][:5])
        row = dict(self.first[12], eff_gas_price_gwei=999, parent_vol_usd=1)
        altered = simulate(self.first[:12] + [row], controls=False)["ledger"][-1]
        before = prefix["ledger"][-1]
        self.assertEqual(altered["lagged_wei"], before["lagged_wei"])
        self.assertNotEqual(altered["taker_wei"], before["taker_wei"])
        for k in ("start_sqrt", "lower_L", "upper_L", "pre_net_eth_flow"):
            self.assertEqual(altered[CANDIDATE][k], before[CANDIDATE][k])

    def test_anchor_and_local_override(self):
        m = Market.prior(self.first[8], 53_000_000, 10)
        a = Anchors.read(m)
        self.assertEqual(a.median, price_x8(a.target_sqrt))
        b = offset(a.target_sqrt, WEI, 1_500_000_000)
        p = Position(b, b.pool)
        for down in (False, True):
            for amount in ((WEI // 8, WEI // 2) if down else (30_000_000, 270_000_000)):
                quote = Schedule(p, m, a)
                fee = quote.quote(down, amount)
                self.assertGreaterEqual(fee, floor_fee(p.pool.sqrt, down, a.oracle, a.median))
                self.assertTrue(MIN_FEE <= fee <= MAX_FEE)
                self.assertEqual(quote.override(down, amount), fee | OVERRIDE_FEE_FLAG)
                self.assertEqual(fee, replace(quote, market=replace(m, steps=50)).quote(down, amount))
                add = replace(quote, net_eth_flow=1 if down else -1)
                lifted = add.quote(down, amount)
                self.assertGreaterEqual(lifted, fee)
                out, _ = p.pool.swap(amount, lifted, down)
                width = a.high - a.low
                limit = (amount * (a.oracle - width) // 10**20 if down else
                         amount * 10**20 // (a.oracle + width))
                self.assertLessEqual(out, limit)

    def test_separate_and_joined_accounting(self):
        for rows, expected, n in ((self.w, 33, 1), (self.u, 30, 3), (self.w + self.u, 71, 3)):
            d = simulate(rows[::-1], controls=False)
            self.assertEqual(d["decisions"], expected)
            self.assertEqual(d["metrics"][CANDIDATE]["fills"], n)
            for name in (CANDIDATE, CONTROL):
                start = Flow(**d["initial"])
                wallet, signed, markout = start, 0, 0
                for row in d["ledger"]:
                    item = row[name]
                    self.assertEqual(signed, item["pre_net_eth_flow"])
                    signed += item["fill"].eth
                    wallet = wallet.after(item["roll"]).after(item["delta"])
                    self.assertEqual(wallet, item["wallet"])
                    self.assertTrue(wallet.funds(ZERO))
                    self.assertTrue(item["uncollected"].funds(ZERO))
                    markout += item["delta"].gain(row["p60_micro"])
                    if item["fill"] != ZERO:
                        consumed = item["fill"].eth if row["side"] == "BUY_ETH" else item["fill"].cash
                        self.assertEqual(consumed + sum(x[1] for x in item["rival_legs_on_fill"]),
                                         row["input_raw"])
                price = d["ledger"][-1]["reference_micro"]
                m = d["metrics"][name]
                self.assertIsNone(m["maker_net_markout_usd"])
                self.assertEqual(m["exact"]["markout"], markout)
                self.assertEqual(m["exact"]["end"], wallet.gain(price) - start.gain(price))

    def test_grids_and_synthetic_separation(self):
        for rows in (self.w, self.u):
            ref = simulate(rows, controls=False)["metrics"][CANDIDATE]
            for steps in (20, 50):
                self.assertEqual(simulate(rows, steps, controls=False)["metrics"][CANDIDATE], ref)
        diagnostic = simulate(self.u, proxy=True)
        self.assertTrue(diagnostic["proxy"])
        self.assertNotIn(NATIVE, diagnostic["metrics"])

    def test_inconsistent_inputs_fail_closed(self):
        with self.assertRaises(ValueError):
            simulate(self.first[:8])
        with self.assertRaises(ValueError):
            simulate(self.first[:8] + [dict(self.first[8], pre_blk=1)], controls=False)
        with self.assertRaises(ValueError):
            simulate(self.first[:8] + [dict(self.first[8], side="oops")], controls=False)
