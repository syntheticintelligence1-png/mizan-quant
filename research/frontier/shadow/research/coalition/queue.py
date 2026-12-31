"""Defer a paid post until a prior profitable shadow auction loses all probe fills."""
from dataclasses import asdict, replace
from itertools import groupby
from statistics import median_low

from ..compact.capital import observe
from ..continuation.frontier import Flow, USD, WEI, ZERO
from ..continuation.replay import Market, scalar
from ..lot.quote import rival_clock
from ..native_grid.portfolio import Position
from ..native_grid.replay import WARMUP, difference, execute_native, raw_input, sample, summarize
from ..native_grid.schedule import Anchors
from ..realized.cycle import Cycle
from ..realized.quote import Offer
from .policy import CoalitionEngine

# Max first and intermediate billable gas in the previous Cell replay, all grids.
# Fixed before this experiment. These are cost estimates, never spendable assets.
OPEN = 270_029
ROLL = 342_816


def trial(engine, wallet, cycle, market, anchors, history):
    book = engine.mint(anchors, market, wallet, history, cycle)
    position = Position(book, book.pool)
    dust = difference(position.withdrawable(), wallet)
    return position, cycle.roll(dust, anchors.high), dust


def schedule(engine, position, market, anchors, cycle, history):
    offer = Offer(position, market, anchors, False, cycle.eth, cycle, True, True, False)
    return engine.post(offer, tuple(t.gas_wei for t in history))


def probe(quote, market, history):
    """Independent reroutes from one snapshot. Never add hypothetical gains to cash."""
    gains = []
    for order in history:
        x = market.amount(order.buy, order.micros)
        nxt, fill, _, _ = execute_native(quote, order.buy, market.raw_book(order.buy, x))
        if fill != ZERO:
            delta = difference(nxt.withdrawable(), quote.position.withdrawable())
            gains.append(delta.gain(market.mark))
    return gains


def activation(armed, gains, market):
    # A zero-gain fill is still a fill. A losing probe also prevents release.
    if armed and not gains:
        return False, True
    return armed or sum(gains) > OPEN * market.gas_wei * market.mark, False


def replay(rows, steps=10, *, transform=None, meter=None):
    ordered = sorted(rows, key=lambda r: (r['blk'], r['tx_index']))
    first = [next(group) for _, group in groupby(ordered, key=lambda r: r['blk'])]
    if len(first) <= WARMUP or steps not in (10, 20, 50):
        raise ValueError("missing warmup or unsupported grid")
    history = list(map(sample, first[:WARMUP]))
    position = None
    cycle = Cycle()
    ledger = []
    armed = False
    for row in first[WARMUP:]:
        market = Market.prior(row, median_low(t.gas_wei for t in history), steps)
        anchors = Anchors.read(market)
        if not ledger:
            initial = wallet = Flow(2600 * USD * WEI // market.mark, 2600 * USD)
        mint, roll, signal = False, ZERO, []
        if position is None:
            # A refused simulation must not leak the candidate's reserve or template.
            engine = CoalitionEngine()
            plan = trial(engine, wallet, cycle, market, anchors, history)
            candidate = schedule(engine, plan[0], market, anchors, plan[1], history)
            signal = probe(candidate, market, history)
            armed, mint = activation(armed, signal, market)
            if mint:
                position, cycle, roll = plan
        elif (cycle.pending * WEI > ROLL * market.gas_wei * market.mark
              and rival_clock("cycle", position, cycle, anchors, False)
              and engine.gate(anchors, market, wallet, history, cycle, position)):
            position, cycle, roll = trial(engine, wallet, cycle, market, anchors, history)
            mint = True
        if mint:
            custody = wallet
        quote = schedule(engine, position, market, anchors, cycle, history) if position else None
        if quote is not None and transform is not None:
            quote = transform(quote)
        # No current trade or effective price above this line.
        order = sample(row)
        x = raw_input(row, market, order)
        if x <= 0 or order.gas_wei <= 0:
            raise ValueError("invalid trade")
        leg = dict(fill=ZERO, fee=None, wallet=wallet, roll=roll, delta=ZERO, mint=mint,
                   before=asdict(cycle), end_sqrt=0, armed=armed)
        if quote is not None:
            ladder = replace(market, gas_wei=order.gas_wei).raw_book(order.buy, x)
            if meter is not None:
                ladder = meter(quote, order.buy, ladder, order.gas_wei)
            nxt, fill, fee, legs = execute_native(quote, order.buy, ladder)
            charge = 0
            if fill != ZERO:
                selected, charge = quote.decision(order.buy, max(fill))
                if selected != fee:
                    raise ArithmeticError("quote changed")
            custody = custody.after(fill)
            wallet = nxt.withdrawable()
            if not custody.funds(wallet) or not wallet.funds(ZERO):
                raise ArithmeticError("withdrawal exceeds custody")
            delta = difference(wallet, position.withdrawable())
            cycle = cycle.settle(delta, charge)
            leg.update(fill=fill, fee=fee, wallet=wallet, delta=delta, start_sqrt=position.pool.sqrt,
                       end_sqrt=nxt.pool.sqrt, lower_L=nxt.book.bid, upper_L=nxt.book.ask,
                       capital=observe(quote, ladder, order.buy, fill, restore=False),
                       charge=charge, legs=legs, growth_x128=nxt.growth)
            if transform is not None and fill != ZERO:
                leg["audit"] = quote.audit(order.buy, max(fill))
            engine.advance(quote, order.buy, fill, nxt)
            position = nxt
        leg.update(after=asdict(cycle))
        ledger.append(dict(block=row['blk'], tx=row['tx'], tx_index=row['tx_index'], cycle=leg,
                           signal=signal, anchors=asdict(anchors), lagged_wei=market.gas_wei,
                           reference_micro=market.mark, taker_wei=order.gas_wei, input_raw=x,
                           side=row['side'], p60_micro=scalar(row['p60_v3_1bp'], USD)))
        history = history[1:] + [order]
    report = summarize(ledger, 'cycle', initial)
    report['mints'] = sum(r['cycle']['mint'] for r in ledger)
    return dict(initial=initial._asdict(), after=report, new_ledger=ledger)
