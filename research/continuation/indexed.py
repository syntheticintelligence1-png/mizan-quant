"""Offline direct-output benchmark. This is a different settlement mechanism."""
from dataclasses import dataclass
from functools import cache
from typing import TYPE_CHECKING

from .frontier import Flow, WEI, ZERO
from .pricing import DirectOffer, Side

if TYPE_CHECKING:
    from .replay import Market


@dataclass(frozen=True, slots=True)
class Indexed:
    """Post one function of own input, with an LP floor and trader improvement.

    margin is in USDC micros in addition to the mandatory one raw unit.
    floor_pips is a minimum LP edge relative to marked input.
    """
    market: "Market"
    wallet: Flow
    margin: int = 0
    floor_pips: int = 0

    def __post_init__(self):
        if (not self.wallet.funds(ZERO) or type(self.margin) is not int or
                self.margin < 0 or type(self.floor_pips) is not int or
                not 0 <= self.floor_pips <= 1_000_000):
            raise ValueError("invalid quote settings")

    def output(self, buy, x):
        """The LP only sees x. Rebuild rival competition for x in isolation."""
        m = self.market
        standalone = m.raw_book(buy, x)
        outside = max(0, standalone.routes[0].net or 0)
        unit = WEI if buy else m.mark
        extra = (self.margin * WEI + unit - 1) // unit
        out = outside + standalone.cost + extra + 1
        value_in = x * (m.mark if buy else WEI)
        if out * unit * 1_000_000 > value_in * (1_000_000 - self.floor_pips):
            return None
        return out if out <= (self.wallet.cash if buy else self.wallet.eth) else None

    def route(self, buy, book, cap=None, lookup=None):
        # Only the trader evaluates alternatives on the parent-sized ladder.
        if lookup is None:
            lookup = self.output
        best = max(0, book.routes[0].net or 0)
        fill = ZERO
        for r in book.routes:
            if cap is not None and r.x > cap:
                break
            if r.x and r.net is not None:
                out = lookup(buy, r.x)
                if out is not None and r.net + out - book.cost > best:
                    best = r.net + out - book.cost
                    fill = Flow(r.x, -out) if buy else Flow(-out, r.x)
        return fill


def reserve(mark, buy, cap):
    """The mark floor bounds every output, even off the training ladder."""
    return Flow(0, cap * mark // WEI) if buy else Flow(cap * WEI // mark, 0)


def direct_menu(market, buy, books, caps, margin):
    """Use exactly the same capital compiler for the direct settlement model."""
    choices = [Side(None, (ZERO,) * len(books), ZERO)]
    if not books:
        return tuple(choices)
    q = Indexed(market, reserve(market.mark, buy, max(caps)), margin)
    lookup = cache(q.output)
    for cap in sorted(set(caps)):
        flows = tuple(q.route(buy, b, cap, lookup) for b in books)
        if not any(d != ZERO for d in flows):
            continue
        choices.append(Side(DirectOffer(margin, cap), flows, reserve(market.mark, buy, cap)))
    return tuple(choices)
