"""Chronological shadow experiment on recorded pool states and order proxies."""
from dataclasses import asdict, dataclass, replace
from decimal import Decimal
from functools import cache
from itertools import groupby
import json
from pathlib import Path
from statistics import median_low

from .amm import NoLiquidity, Pool, Q96
from .capital import Band, compare, execute, lock
from .ceiling import ceiling
from .frontier import Flow, USD, WEI, ZERO, compile_policy
from .indexed import Indexed, direct_menu, reserve
from .pricing import Book, DirectOffer, combine, settle, side_menu
from .router import build_book

SOURCE = Path(__file__).resolve().parents[2] / "results/unwon_mainnet_opportunity_set.json"


def scalar(value, unit):
    return int(Decimal(str(value)) * unit)


@dataclass(frozen=True, slots=True)
class Sample:
    buy: bool
    micros: int
    gas_wei: int

    @classmethod
    def read(cls, row):
        if row["side"] not in ("BUY_ETH", "SELL_ETH"):
            raise ValueError("unknown pool side")
        return cls(row["side"] == "BUY_ETH", scalar(row["parent_vol_usd"], USD),
                   scalar(row["eff_gas_price_gwei"], 10**9))


@dataclass(frozen=True, slots=True)
class Market:
    pool: Pool
    rivals: tuple
    mark: int
    gas_wei: int
    steps: int

    @classmethod
    def prior(cls, row, gas_wei, steps):
        if row["pre_blk"] != row["blk"] - 1:
            raise ValueError("expected parent-block state")

        def pool(key):
            p = row[key + "_pre"]
            return Pool(int(p["sqrtPriceX96"]), int(p["liquidity"]))

        # v3 is USDC/token0. Both v4 snapshots use ETH/token0.
        ref = pool("v3_1bp")
        rivals = (("v3_1bp", ref, 100, False),
                  ("v3_5bp", pool("v3_5bp"), 500, False),
                  ("v4_5bp", pool("canon_v4_5bp"), 500, True))
        return cls(pool("mizan"), rivals, WEI * Q96**2 // ref.sqrt**2, gas_wei, steps)

    def amount(self, buy, micros):
        return micros * WEI // self.mark if buy else micros

    def book(self, buy, micros):
        return self.raw_book(buy, self.amount(buy, micros))

    def raw_book(self, buy, raw):
        def cost(units):
            wei = self.gas_wei * units
            return (wei * self.mark + WEI - 1) // WEI if buy else wei

        def quote(pool, fee, eth_first):
            def out(x):
                try:
                    return pool.swap(x, fee, buy == eth_first)[0]
                except NoLiquidity:
                    return None
            return out

        venues = tuple((name, quote(p, fee, first), cost(85_000))
                       for name, p, fee, first in self.rivals)
        return Book(build_book(raw, self.steps, venues), cost(115_000))


def prepare(market, history, direct_margin=None):
    """The incoming side, size, effective gas and future reference are unavailable."""
    menus = []
    for buy in (True, False):
        sizes = [s.micros for s in history if s.buy == buy]
        books = [market.book(buy, x) for x in sizes]
        caps = [market.amount(buy, cap * USD) for cap in (100, 250, 500, 1000)]
        if direct_margin is None:
            menus.append(side_menu(market.pool, buy, books, caps))
        else:
            menus.append(direct_menu(market, buy, books, caps, direct_margin))
    return combine(*menus, (1,) * len(history))


def _dollars(gain):
    return round(gain / (WEI * USD), 8)


def replay(rows, lookback=8, steps=10, capital=5200, horizon=2, realized_gas=False,
           direct_margin=None):
    """Each included block uses one pre-state and one blind quote per policy."""
    if (type(lookback) is not int or lookback < 1 or type(horizon) is not int or
            horizon < 2 or type(capital) is not int or capital <= 0):
        raise ValueError("expected positive lookback, integer dollars and horizon >= 2")
    ordered = sorted(rows, key=lambda r: (r["blk"], r["tx_index"]))
    first = [next(group) for _, group in groupby(ordered, key=lambda r: r["blk"])]
    if len(first) <= lookback:
        raise ValueError("insufficient distinct blocks")
    history = [Sample.read(r) for r in first[:lookback]]
    ledger = []
    for row in first[lookback:]:
        gas = median_low(h.gas_wei for h in history)
        m = Market.prior(row, gas, steps)
        if not ledger:
            cash = capital * USD // 2
            initial = Flow(cash * WEI // m.mark, capital * USD - cash)
            wallets = dict.fromkeys((1, horizon), initial)
            direct = dict.fromkeys((0, 1_000, 10_000, 50_000), initial)
            first_mark = m.mark
            paths = dict.fromkeys(wallets, (Band(0, cash + 1),))
        stage, offers = prepare(m, history, direct_margin)
        policy = compile_policy([stage] * horizon, m.mark)
        posts = {}
        locked = {}
        for h, wallet in wallets.items():
            t = horizon - h
            d = policy.choose(wallet, t)
            posts[h] = (offers[d.name], len(policy.fronts[t]), d)
            locked[h] = lock(policy, t, paths[h], first_mark)
            if locked[h][-1][2] != d.name:
                raise ArithmeticError("capital path and direct policy disagree")
        indexed = {k: Indexed(m, w, k) for k, w in direct.items()}
        # Only now do we reveal the incoming order to the modeled router.
        actual = Sample.read(row)
        taker = replace(m, gas_wei=actual.gas_wei) if realized_gas else m
        b = taker.book(actual.buy, actual.micros)
        bound = ceiling(m.pool, actual.buy, b, m.mark)
        entry = {"block": row["blk"], "mark": m.mark, "gas_wei": gas,
                 "taker_gas_wei": taker.gas_wei,
                 "input_proxy": m.amount(actual.buy, actual.micros), "side": row["side"],
                 "ceiling": asdict(bound), "ceiling_gain": bound.fill.gain(m.mark)}

        @cache
        def outcome(name):
            offer = offers[name][0 if actual.buy else 1]
            if isinstance(offer, DirectOffer):
                collateral = reserve(m.mark, actual.buy, offer.cap)
                quote = Indexed(m, collateral, offer.margin)
                return quote.route(actual.buy, b, offer.cap)
            return settle(m.pool, actual.buy, b, offer)

        for h, (pair, labels, decision) in posts.items():
            paths[h] = execute(locked[h], outcome, first_mark)
            fill = outcome(decision.name)
            upper = entry["ceiling_gain"] if direct_margin is None else bound.relaxed_gain
            if fill.gain(m.mark) > upper:
                raise ArithmeticError("quote exceeds full-information bound")
            wallets[h] = wallets[h].after(fill)
            if initial.after(paths[h][-1].delta) != wallets[h]:
                raise ArithmeticError("symbolic and direct wallets disagree")
            if not wallets[h].funds(ZERO):
                raise ArithmeticError("posted cap breached collateral")
            entry[str(h)] = {
                "posted": [asdict(x) if x else None for x in pair],
                "thresholds": labels,
                "expected_usd": round(float(decision.total_usd), 8),
                "delta": fill._asdict(), "wallet": wallets[h]._asdict(),
            }
        entry["direct_output"] = {}
        for margin, quote in indexed.items():
            fill = quote.route(actual.buy, b)
            direct[margin] = direct[margin].after(fill)
            if not direct[margin].funds(ZERO) or not 0 <= fill.gain(m.mark) <= bound.relaxed_gain:
                raise ArithmeticError("invalid direct-output fill")
            entry["direct_output"][str(margin)] = fill._asdict()
        ledger.append(entry)
        history = history[1:] + [actual]

    # The last block's pre-trade reference is already known at the last post.
    # A single common mark values both the strategy and the untouched wallet.
    def summarize(fills, w):
        spot = sum(d.gain(r["mark"]) for d, r in zip(fills, ledger))
        end_gain = w.gain(m.mark) - initial.gain(m.mark)
        return {
            "fills": sum(d != ZERO for d in fills),
            "volume_usd": round(sum(abs(d.cash) for d in fills) / USD, 6),
            "ending": w._asdict(),
            "end_minus_hold_usd": _dollars(end_gain),
            "execution_at_pretrade_marks_usd": _dollars(spot),
            "inventory_revaluation_usd": _dollars(end_gain - spot),
        }

    stats = {}
    for h, w in wallets.items():
        stats[str(h)] = summarize([Flow(**r[str(h)]["delta"]) for r in ledger], w)
        stats[str(h)].update(
            posts=sum(any(r[str(h)]["posted"]) for r in ledger),
            max_thresholds=max(r[str(h)]["thresholds"] for r in ledger))
    indexed_stats = {
        str(k): summarize([Flow(**r["direct_output"][str(k)]) for r in ledger], w)
        for k, w in direct.items()
    }
    bands = []
    counts = {"ahead": 0, "behind": 0, "equal": 0}
    for lo, hi, a, b, diff in compare(paths[1], paths[horizon], m.mark):
        key = "ahead" if diff > 0 else "behind" if diff < 0 else "equal"
        counts[key] += hi - lo
        bands.append({"from_total_micro_usd": 2 * lo, "through_total_micro_usd": 2 * (hi - 1),
                      "one_step": asdict(a)["delta"], "continuation": asdict(b)["delta"],
                      "one_step_fills": a.fills, "continuation_fills": b.fills,
                      "advantage_usd": _dollars(diff), "advantage_numerator": diff})
    return {"input_rows": len(ordered), "distinct_blocks": len(first), "lookback": lookback,
            "decisions": len(ledger), "grid_steps": steps, "start": initial._asdict(),
            "direct_margin_micros": direct_margin, "realized_taker_gas": realized_gas,
            "capital_usd": capital, "final_mark": m.mark, "policies": stats,
            "direct_output_by_margin_micros": indexed_stats,
            "different_posts": sum(r["1"]["posted"] != r[str(horizon)]["posted"] for r in ledger),
            "ex_post_spot_bound": {
                "positive_orders": sum(r["ceiling_gain"] > 0 for r in ledger),
                "fee_bounded_usd": _dollars(sum(r["ceiling_gain"] for r in ledger)),
                "any_output_usd": _dollars(sum(r["ceiling"]["relaxed_gain"] for r in ledger)),
            },
            "capital_counts": counts, "capital_bands": bands, "ledger": ledger}


def dataset():
    return json.loads(SOURCE.read_text(encoding="utf-8"), parse_float=Decimal)["orders"]
