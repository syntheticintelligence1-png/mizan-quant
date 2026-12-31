"""Chronological arms using the earlier experiment's router and accounting."""
from dataclasses import asdict, replace
from itertools import groupby
from statistics import median_low

from ..continuation.frontier import Flow, USD, WEI, ZERO
from ..continuation.replay import Market, scalar
from ..native_grid.centered import offset
from ..native_grid.inverse import price_x8
from ..native_grid.portfolio import Position
from ..native_grid.replay import (
    WARMUP, difference, execute_native, raw_input, sample, summarize,
)
from ..native_grid.schedule import Anchors
from .cycle import Cycle
from .quote import Offer

ARMS = ("cycle", "all_updates", "blind", "no_credit", "no_repair", "opening_only")


def should_mint(arm, position, state, anchors, changed):
    if position is None:
        return True
    spot = price_x8(position.pool.sqrt)
    move = anchors.median - spot
    if arm == "all_updates":
        return changed
    if arm == "blind":
        # Sensitivity without the observed historical keeper clock.
        ticks = position.pool.ticks
        changed = abs(move) > price_x8(ticks[-1][0]) - price_x8(ticks[0][0])
    return changed and (not state.eth or move * state.eth > 0)


def run(rows, steps=10, proxy=False, arms=ARMS, *, wrap=None, extra_units=0, clock=should_mint, audit_route=None,
        factory=None, gate=None, observe=None, advance=None):
    if type(extra_units) is not int or extra_units < 0:
        raise ValueError("invalid extra gas units")
    if not arms or set(arms) - set(ARMS) or len(set(arms)) != len(arms):
        raise ValueError("invalid experiment arms")
    ordered = sorted(rows, key=lambda r: (r["blk"], r["tx_index"]))
    first = [next(g) for _, g in groupby(ordered, key=lambda r: r["blk"])]
    if len(first) <= WARMUP or steps not in (4, 8, 10, 16, 20, 32, 50, 64):
        raise ValueError("invalid sample or grid")
    history = [sample(r) for r in first[:WARMUP]]
    states = dict.fromkeys(arms, Cycle())
    pos, custody, ledger = {}, {}, []
    last_depth = None
    for row in first[WARMUP:]:
        m = Market.prior(row, median_low(s.gas_wei for s in history), steps)
        a = Anchors.read(m)
        changed = m.pool.liquidity != last_depth
        last_depth = m.pool.liquidity
        if proxy:
            curve = replace(m.rivals[0][1], liquidity=max(10**18, m.rivals[1][1].liquidity))
            m = replace(m, rivals=(("hypothetical_30bp", curve, 3000, False),))
        if not ledger:
            initial = Flow(2600 * USD * WEI // m.mark, 2600 * USD)
            wallets = dict.fromkeys(arms, initial)
        quotes, rolls, minted = {}, {}, {}
        for k in arms:
            minted[k] = clock(k, pos.get(k), states[k], a, changed)
            if minted[k] and gate is not None and k in pos:
                minted[k] = gate(a, m, wallets[k], history, states[k], pos[k])
            rolls[k] = ZERO
            if minted[k]:
                b = (offset(a.target_sqrt, *wallets[k]) if factory is None else
                     factory(a, m, wallets[k], history, states[k]))
                pos[k] = Position(b, b.pool)
                custody[k] = wallets[k]
                rolls[k] = difference(pos[k].withdrawable(), wallets[k])
                states[k] = states[k].roll(rolls[k], a.high)
            quotes[k] = Offer(pos[k], m, a, False, states[k].eth, states[k],
                              k != "no_repair", k != "no_credit", k == "opening_only")
            if wrap is not None:
                quotes[k] = wrap(quotes[k], tuple(t.gas_wei for t in history))
        # Current gas and order are hidden until after construction.
        order = sample(row)
        x = raw_input(row, m, order)
        if x <= 0 or order.gas_wei <= 0:
            raise ValueError("nonpositive order or gas")
        ladder = replace(m, gas_wei=order.gas_wei).raw_book(order.buy, x)
        if extra_units:
            wei = (115_000 + extra_units) * order.gas_wei
            ladder = replace(ladder, cost=(wei * m.mark + WEI - 1) // WEI if order.buy else wei)
        entry = dict(block=row["blk"], tx=row["tx"], tx_index=row["tx_index"],
                     side=row["side"], input_raw=x, reference_micro=m.mark,
                     taker_wei=order.gas_wei, lagged_wei=m.gas_wei, anchors=asdict(a),
                     prior_depth=m.pool.liquidity)
        for k, q in quotes.items():
            nxt, fill, fee, legs = execute_native(q, order.buy, ladder)
            charge = 0
            if fill != ZERO:
                selected, charge = q.decision(order.buy, fill.eth if order.buy else fill.cash)
                if selected != fee:
                    raise ArithmeticError("selected quote changed")
            new = nxt.withdrawable()
            delta = difference(new, pos[k].withdrawable())
            custody[k] = custody[k].after(fill)
            if not custody[k].funds(new) or not new.funds(ZERO):
                raise ArithmeticError("unfunded withdrawal")
            after = states[k].settle(delta, charge)
            if wrap is not None and fill != ZERO:
                entry.setdefault("pricing", {})[k] = q.audit(order.buy, max(fill))
                if audit_route is not None:
                    entry.setdefault("ranking", {})[k] = audit_route(q, order.buy, ladder, max(fill))
            entry[k] = dict(fill=fill, fee=fee, wallet=new, roll=rolls[k], delta=delta,
                            mint=minted[k], before=asdict(states[k]), after=asdict(after),
                            charge=charge, available=states[k].available,
                            start_sqrt=pos[k].pool.sqrt, end_sqrt=nxt.pool.sqrt,
                            lower_L=nxt.book.bid, upper_L=nxt.book.ask,
                            growth_x128=nxt.growth, legs=legs)
            if observe is not None:
                entry[k]["capital"] = observe(q, ladder, order.buy, fill)
            if advance is not None:
                advance(q, order.buy, fill, nxt)
            states[k], pos[k], wallets[k] = after, nxt, new
        entry["p60_micro"] = scalar(row["p60_v3_1bp"], USD)
        ledger.append(entry)
        history = history[1:] + [order]
    metrics = {}
    for k in arms:
        # The previous summary only counts mints for its own native labels.
        metrics[k] = summarize(ledger, k, initial)
        metrics[k]["mints"] = sum(r[k]["mint"] for r in ledger)
        if extra_units:
            from ..native_grid.replay import ratio, SCALE
            s = metrics[k]
            s["taker_activation_units"] += s["fills"] * extra_units
            s["exact"]["taker_activation"] += sum(
                r["taker_wei"] * r["reference_micro"] * extra_units
                for r in ledger if r[k]["fill"] != ZERO)
            s["taker_activation_usd"] = ratio(s["exact"]["taker_activation"], SCALE)
    return dict(grid_steps=steps, rows=len(rows), decisions=len(ledger), proxy=proxy,
                initial=initial._asdict(), metrics=metrics, ledger=ledger)
