"""Chronological, exact-input ETH/USDC replay. No broadcast or private data."""
from dataclasses import asdict, replace
from decimal import Decimal, localcontext
from fractions import Fraction
from itertools import groupby
import json
from statistics import median_low

from ..continuation.amm import NoLiquidity
from ..continuation.frontier import WEI, USD, ZERO, Flow, compile_policy
from ..continuation.indexed import Indexed, reserve
from ..continuation.pricing import settle
from ..continuation.replay import Market, SOURCE, Sample, dataset, prepare, scalar
from .centered import offset
from .portfolio import Position
from .schedule import Schedule, Anchors

SCALE = WEI * USD
WARMUP = 8
NATIVE = "branch_scalar"
DIRECT = "branch_direct"
CONTROL = "same_book_floor"
CANDIDATE = "two_wall_inverse"


def won():
    path = SOURCE.with_name("canary_42_pretrade_competing_quotes.json")
    return json.loads(path.read_text(encoding="utf-8"), parse_float=Decimal)["fills"]


def sample(row):
    if "fill_index" not in row:
        return Sample.read(row)
    if row["side"] not in ("BUY_ETH", "SELL_ETH"):
        raise ValueError("invalid won side")
    return Sample(row["side"] == "BUY_ETH", scalar(row["mizan_vol_usd"], USD),
                  row["eff_gas_price_wei"])


def raw_input(row, market, actual):
    if "fill_index" not in row:
        return market.amount(actual.buy, actual.micros)
    if actual.buy:
        return scalar(row["pool_dETH"], WEI)
    return scalar(row["pool_dUSDC"], USD)


def difference(x, y):
    return Flow(x.eth - y.eth, x.cash - y.cash)


def reference(market, history, wallet, direct):
    """Run the pinned two-step continuation solver on the same history."""
    stage, offers = prepare(market, history, 0 if direct else None)
    policy = compile_policy((stage, stage), market.mark)
    return offers[policy.choose(wallet).name]


def execute_reference(m, offers, down, book, direct):
    leg = offers[0 if down else 1]
    if leg is None:
        return ZERO, None
    if direct:
        locked = reserve(m.mark, down, leg.cap)
        return Indexed(m, locked, leg.margin).route(down, book, leg.cap), None
    return settle(m.pool, down, book, leg), leg.fee


def execute_native(schedule, down, book):
    """Ties favor the smaller MIZAN leg. Never book a partial fill."""
    old = schedule.position
    best = max(0, book.routes[0].net or 0)
    chosen = None
    for cut in book.routes:
        if not cut.x or cut.net is None:
            continue
        fee = schedule.quote(down, cut.x)
        try:
            out = old.pool.swap(cut.x, fee, down)[0]
        except NoLiquidity:
            continue
        score = cut.net + out - book.cost
        if score > best:
            best, chosen = score, (cut, fee, out)
    if chosen is None:
        return old, ZERO, None, ()
    cut, fee, expected = chosen
    out, pos = old.settle(cut.x, fee, down)
    if expected != out:
        raise ArithmeticError("quoted output changed")
    fill = Flow(cut.x, -out) if down else Flow(-out, cut.x)
    return pos, fill, fee, cut.legs


def ratio(num, den, places=9):
    if not den:
        return None
    with localcontext() as ctx:
        ctx.prec = 60
        return f"{Decimal(num) / Decimal(den):.{places}f}"


def summarize(ledger, name, initial):
    volume = markout = fills = active_cost = refresh = spot = 0
    inventory = Fraction()
    prior = initial
    for r in ledger:
        leg = r[name]
        wallet, delta, fill = leg["wallet"], leg["delta"], leg["fill"]
        if not wallet.funds(ZERO) or prior.after(leg["roll"]).after(delta) != wallet:
            raise ArithmeticError("unfunded or unreconciled wallet")
        prior = wallet
        price = r["reference_micro"]
        inventory += abs(Fraction(100 * wallet.eth * price, wallet.gain(price)) - 50)
        spot += delta.gain(price)
        markout += delta.gain(r["p60_micro"])
        refresh += int(leg["mint"])
        if fill != ZERO:
            fills += 1
            volume += abs(fill.cash)
            active_cost += 115_000 * r["taker_wei"] * price
    end = wallet.gain(price) - initial.gain(price)
    mean = inventory / len(ledger)
    return {
        "fills": fills, "volume_usd": ratio(volume, USD, 6),
        "trade_markout_usd": ratio(markout, SCALE),
        "trade_markout_bps": ratio(markout * 10_000, volume * WEI),
        "end_minus_hodl_usd": ratio(end, SCALE),
        "execution_at_prior_usd": ratio(spot, SCALE),
        "mean_abs_inventory_error_pp": ratio(mean.numerator, mean.denominator),
        "mints": refresh if name in (CONTROL, CANDIDATE) else None,
        "taker_activation_units": 115_000 * fills,
        "taker_activation_usd": ratio(active_cost, SCALE),
        "maker_gas_usd": None,
        "maker_net_markout_usd": None, "maker_net_end_usd": None,
        "ending": wallet._asdict(),
        "exact": {"volume_micro": volume, "markout": markout, "end": end,
                  "taker_activation": active_cost, "denominator": SCALE},
    }


def simulate(rows, steps=10, *, proxy=False, controls=True):
    ordered = sorted(rows, key=lambda r: (r["blk"], r["tx_index"]))
    first = [next(g) for _, g in groupby(ordered, key=lambda r: r["blk"])]
    if len(first) <= WARMUP or steps not in (10, 20, 50):
        raise ValueError("insufficient blocks or unsupported grid")
    history = [sample(r) for r in first[:WARMUP]]
    ledger, positions = [], {}
    legacy = (NATIVE, DIRECT) if controls and not proxy else ()
    names = legacy + (CONTROL, CANDIDATE)
    exposure = dict.fromkeys(names, 0)
    last_depth = None
    for row in first[WARMUP:]:
        m = Market.prior(row, median_low(s.gas_wei for s in history), steps)
        anchors = Anchors.read(m)
        if proxy:
            # A diagnostic only. This changes fee and depth on the ETH/USDC
            # tape and cannot supply observations of another token pair.
            curve = replace(m.rivals[0][1], liquidity=max(10**18, m.rivals[1][1].liquidity))
            m = replace(m, rivals=(("hypothetical_30bp", curve, 3000, False),))
        if not ledger:
            cash = 2600 * USD
            initial = Flow(cash * WEI // m.mark, cash)
            wallets = dict.fromkeys(names, initial)
            custody = wallets.copy()
        # This clock observes B-1 MIZAN depth. It is a common exogenous
        # maintenance proxy. A depth change need not be a real keeper call.
        refresh = m.pool.liquidity != last_depth
        last_depth = m.pool.liquidity
        offers = {k: reference(m, history, wallets[k], k == DIRECT) for k in legacy}
        schedules = {}
        for k in (CONTROL, CANDIDATE):
            if refresh:
                b = offset(anchors.target_sqrt, *wallets[k])
                positions[k] = Position(b, b.pool)
            schedules[k] = Schedule(positions[k], m, anchors, k == CONTROL, exposure[k])
        # Only the router learns the parent, side and current effective price.
        actual = sample(row)
        amount = raw_input(row, m, actual)
        if amount <= 0 or actual.gas_wei <= 0:
            raise ValueError("nonpositive source input or gas")
        book = replace(m, gas_wei=actual.gas_wei).raw_book(actual.buy, amount)
        record = dict(block=row["blk"], tx_index=row["tx_index"], tx=row["tx"],
                      source="won" if "fill_index" in row else "unwon",
                      side=row["side"], input_raw=amount, reference_micro=m.mark,
                      anchor=asdict(anchors), lagged_wei=m.gas_wei, taker_wei=actual.gas_wei)
        for k in names:
            old = wallets[k]
            if k in legacy:
                fill, fee = execute_reference(m, offers[k], actual.buy, book, k == DIRECT)
                new, roll = old.after(fill), ZERO
                details = {"posted": [asdict(o) if o else None for o in offers[k]]}
            else:
                pos = positions[k]
                roll = difference(pos.withdrawable(), old)
                if max(roll) > 0:
                    raise ArithmeticError("mint created tokens")
                nxt, fill, fee, legs = execute_native(schedules[k], actual.buy, book)
                positions[k] = nxt
                new = nxt.withdrawable()
                details = {"start_sqrt": pos.pool.sqrt, "end_sqrt": nxt.pool.sqrt,
                           "seam": pos.book.tick, "lower_L": pos.book.bid,
                           "upper_L": pos.book.ask, "growth_x128": nxt.growth,
                           "rival_legs_on_fill": legs}
            # Attribute only collectible assets. Mint/burn and fee rounding
            # can leave residue in the manager that never becomes LP wealth.
            if refresh and k not in legacy:
                custody[k] = old
            custody[k] = custody[k].after(fill)
            dust = difference(custody[k], new)
            if not dust.funds(ZERO) or not new.funds(ZERO):
                raise ArithmeticError("pool cannot fund withdrawal")
            details["uncollected"] = dust
            details["pre_net_eth_flow"] = exposure[k]
            exposure[k] += fill.eth
            wallets[k] = new
            record[k] = dict(fill=fill, wallet=new, roll=roll, fee=fee,
                             delta=difference(new, old.after(roll)),
                             mint=refresh and k not in legacy, **details)
        record["p60_micro"] = scalar(row["p60_v3_1bp"], USD)
        ledger.append(record)
        history = history[1:] + [actual]
    return {"rows": len(rows), "distinct_blocks": len(first), "warmup": WARMUP,
            "decisions": len(ledger), "grid_steps": steps, "proxy": proxy,
            "initial": initial._asdict(),
            "metrics": {k: summarize(ledger, k, initial) for k in names}, "ledger": ledger}
