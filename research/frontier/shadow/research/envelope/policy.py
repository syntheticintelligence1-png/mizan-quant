"""Two-sided projection of the funded quote onto venue and gas constraints."""
from dataclasses import dataclass

from ..continuation.amm import NoLiquidity, Q96
from ..lot.quote import thresholds
from ..native_grid.geometry import MAX_DELTA
from ..native_grid.inverse import MAX_FEE, MIN_FEE, price_x8
from ..native_grid.schedule import Anchors, whole_path_ceiling
from ..realized.cycle import PRICE_SCALE
from ..reserve.policy import Engine, Transport


def output_bounds(a, down, amount):
    """Min and max directional output across the price interval, rounded down."""
    if down:
        return amount * a.low // PRICE_SCALE, amount * a.high // PRICE_SCALE
    return amount * PRICE_SCALE // a.high, amount * PRICE_SCALE // a.low


def clears_roots(change, market):
    """Test collectible changes at unrounded venue spot in raw token units."""
    for _, pool, _, eth0 in market.rivals:
        n, d = pool.sqrt**2, Q96**2
        if not eth0:
            n, d = d, n
        if change.cash * d + change.eth * n < 0:
            return False
    return True


def displaced(previous, current, book_price, down):
    """Require both successive intervals to be strictly ordered toward the book."""
    if down:
        return previous.high < current.low and current.high < book_price
    return previous.low > current.high and current.low > book_price


def covered(cycle, anchors):
    """At the worse endpoint, does the open lot still cover one whole spread?"""
    mark = anchors.low if cycle.eth > 0 else anchors.high
    return (cycle.eth * cycle.basis < 0 and
            cycle.basis * PRICE_SCALE + cycle.eth * mark >=
            abs(cycle.eth) * (anchors.high - anchors.low))


@dataclass(frozen=True, slots=True)
class Envelope(Transport):
    previous: Anchors | None = None

    def solve(self, down, x):
        base = super(Envelope, self).solve(down, x)
        q = self.live.original
        c, a = q.cycle, q.anchors
        if not c.eth or self.previous is None or base["debit"]:
            return base
        adding = (c.eth > 0) == down
        cap, top = output_bounds(a, down, x)
        if not 0 < cap < MAX_DELTA:
            return base
        prior = base["new_fee"]
        pool = q.position.pool
        try:
            old = pool.swap(x, prior, down)[0]
            if base["rule"] == "both_costs":
                # An already unanimous repair. Dispersion replaces overlapping
                # two-leg charges only when it exceeds their combined effect.
                goal = max(base["bound"], base["lot_out"] - (top - cap))
                if adding or not 0 < goal < old:
                    return base
                fee = min(MAX_FEE, whole_path_ceiling(q.position, x, goal, down))
                if fee <= prior:
                    return base
                rule = "dispersion"
                audit = dict(unanimous_bound=base["bound"], lot_out=base["lot_out"])
            else:
                if adding:
                    if not q.allow_credit or not displaced(
                            self.previous, a, price_x8(pool.sqrt), down):
                        return base
                elif not q.allow_repair or not covered(c, a):
                    return base
                costs = self.live.bid if down else self.live.ask
                strikes = thresholds(q, costs, down, x)
                if not strikes or old >= strikes[0] or cap < strikes[0]:
                    return base
                # A full minimum-fee swap rules out capacity holes. Find
                # the first pip for which the cap cannot be exceeded.
                natural = pool.swap(x, MIN_FEE, down)[0]
                first = MIN_FEE
                if natural > cap:
                    limit = whole_path_ceiling(q.position, x, cap + 1, down)
                    if limit < MIN_FEE:
                        raise ArithmeticError("missed reachable output")
                    first = limit + 1
                if first >= prior:
                    return base
                available = pool.swap(x, first, down)[0]
                if available < strikes[0]:
                    return base
                goal = max(v for v in strikes if v <= available)
                # A repair can extract the slack of the last cleared strike.
                # Leave it with the router on an exposure-increasing quote.
                fee = first if adding else whole_path_ceiling(q.position, x, goal, down)
                if not first <= fee < prior:
                    raise ArithmeticError("inconsistent execution interval")
                rule = "extend" if adding else "repair"
                audit = dict(first_fee=first, available=available, strikes=strikes,
                             previous_low=self.previous.low, previous_high=self.previous.high)
            out = pool.swap(x, fee, down)[0]
            if not goal <= out <= (old if rule == "dispersion" else cap):
                raise ArithmeticError("quote outside envelope")
            delta = q.change(down, x, fee)
        except NoLiquidity:
            return base

        # Gross swap output alone cannot certify the withdrawable portfolio.
        if not ((delta.cash < 0 < delta.eth) if down else (delta.eth < 0 < delta.cash)):
            return base
        if abs(delta.eth) > abs(c.eth) or not clears_roots(delta, q.market):
            return base
        margin = delta.cash * PRICE_SCALE + delta.eth * (a.low if down else a.high)
        matched = None if adding else delta.cash + c.basis * abs(delta.eth) // abs(c.eth)
        if margin < 0 or (matched is not None and matched < 0):
            return base
        return dict(rule=rule, debit=0, new_fee=fee, prior_fee=prior, prior_output=old,
                    cap=cap, top=top, goal=goal, final_output=out, matched_micro=matched,
                    worst_margin_numerator=margin, **audit)


class EnvelopeEngine(Engine):
    """One ordered history per tape. Probing an offer never advances history."""

    def __init__(self):
        super().__init__()
        self.previous = None

    def post(self, q, past):
        base = super().post(q, past)
        offer = Envelope(base.live, base.template, base.residual, self.previous)
        self.previous = q.anchors
        return offer
