"""A tick-aligned, fully funded position with a freely chosen interior slot0."""
from dataclasses import dataclass

from ..continuation.amm import Pool, Q96, sqrt_at_tick, NoLiquidity
from .inverse import up
from .geometry import MAX_DELTA, MAX_PER_TICK, fund, principal


def align(s):
    if not sqrt_at_tick(-887270) <= s < sqrt_at_tick(887270):
        raise ValueError("out of tick range")
    lo, hi = -88727, 88727
    while lo + 1 < hi:
        i = (lo + hi) // 2
        if sqrt_at_tick(10*i) <= s:
            lo = i
        else:
            hi = i
    return 10*lo


@dataclass(frozen=True, slots=True)
class Offset:
    """Optimal active depth at a chosen price, with the surplus on a second wall."""
    pool: Pool
    idle: tuple[int, int]
    mint: tuple[int, int]
    bid: int
    ask: int
    tick: int

    def burn(self, price):
        return principal(self.pool.ticks, self.bid, self.ask, price)


def offset(s, eth, cash):
    if any(type(v) is not int or not 0 <= v <= MAX_DELTA for v in (eth, cash)):
        raise ValueError("balances must fit signed settlement")
    tick = align(s)
    lo, hi = sqrt_at_tick(tick), sqrt_at_tick(tick + 10)
    if s == lo:
        return fund(tick, eth, cash)
    # Exact budgets for the unique active ten-tick cell.
    by_e = eth * s * hi // (Q96 * (hi - s))
    by_u = cash * Q96 // (s - lo)
    L = min(by_e, by_u)
    if not L:
        raise NoLiquidity("empty active cell")
    e = up(L * Q96 * (hi - s), s * hi)
    u = up(L * (s - lo), Q96)
    if by_e <= by_u:
        # ETH exhausted. The remaining quote asset bids below the cell.
        mid = lo
        lo = sqrt_at_tick(tick - 10)
        bid, ask = (cash-u) * Q96 // (mid-lo), L
        u += up(bid * (mid-lo), Q96)
    else:
        # Cash exhausted. The remaining ETH sits above the cell.
        mid = hi
        tick += 10
        hi = sqrt_at_tick(tick + 10)
        bid, ask = L, (eth-e) * mid * hi // (Q96 * (hi-mid))
        e += up(ask * Q96 * (hi-mid), mid*hi)
    if e > eth or u > cash or bid + ask > MAX_PER_TICK:
        raise ValueError("invalid mint")
    tape = ((lo, bid), (mid, ask-bid), (hi, -ask))
    return Offset(Pool(s, L, tape), (eth-e, cash-u), (e, u), bid, ask, tick)
