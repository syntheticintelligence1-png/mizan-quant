"""Ex-post bound for arbitrary single-leg fee schedules on one router grid."""
from dataclasses import dataclass

from .amm import PIP
from .frontier import Flow, ZERO
from .pricing import Offer


@dataclass(frozen=True, slots=True)
class Certificate:
    outside: int
    required: int
    offer: Offer | None
    fill: Flow
    relaxed_gain: int


def ceiling(pool, buy_eth, book, mark, low=50, high=50_000):
    """Best possible mark if the LP can see the order and reject every other cut.

    Relaxations include unlimited inventory, exact knowledge of the parent and
    complete freedom to select one admissible positive cut. The reference mark
    is for scoring only. Never feed this certificate to the policy compiler.
    """
    if (pool.ticks or not pool.liquidity or type(mark) is not int or mark <= 0 or
            type(low) is not int or type(high) is not int or not 0 <= low <= high < PIP):
        raise ValueError("expected a positive mark, active single band and valid fees")
    outside = max([0] + [r.net for r in book.routes if not r.x and r.net is not None])
    required = relaxed = 0
    best = ZERO
    offer = None
    for r in book.routes:
        if not r.x or r.net is None:
            continue
        # Ties lose to x=0. Even an arbitrary schedule must transfer this much.
        minimum = max(0, outside + book.cost - r.net + 1)

        def flow(out):
            return Flow(r.x, -out) if buy_eth else Flow(-out, r.x)

        relaxed = max(relaxed, flow(minimum).gain(mark))
        if pool.swap(r.x, low, buy_eth)[0] < minimum:
            continue
        lo, hi = low, high
        while lo < hi:
            mid = (lo + hi + 1) // 2
            if pool.swap(r.x, mid, buy_eth)[0] >= minimum:
                lo = mid
            else:
                hi = mid - 1
        d = flow(pool.swap(r.x, lo, buy_eth)[0])
        if d.gain(mark) > best.gain(mark):
            required, best, offer = minimum, d, Offer(lo, r.x)
    return Certificate(outside, required, offer, best, relaxed)
