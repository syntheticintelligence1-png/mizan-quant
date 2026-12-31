"""Persistent two-wall book. Advance principal and fee growth only on settled fills."""
from dataclasses import dataclass, replace

from ..continuation.amm import NoLiquidity, PIP, Pool, Q96
from ..continuation.frontier import Flow
from .centered import Offset
from .geometry import Book, Q128, MAX_DELTA, fund
from .inverse import up


def net_to_edge(s, t, liquidity, down):
    if not liquidity:
        return 0
    if down:
        return up(liquidity * Q96 * (s - t), s*t)
    return up(liquidity * (t - s), Q96)


@dataclass(frozen=True, slots=True)
class Position:
    book: Book | Offset
    pool: Pool
    # ETH and cash fee growth inside the lower and upper positions.
    growth: tuple[int, int, int, int] = (0, 0, 0, 0)

    @classmethod
    def place(cls, tick, wallet):
        b = fund(tick, *wallet)
        return cls(b, b.pool)

    def withdrawable(self):
        e, u = self.book.burn(self.pool.sqrt)
        a, b, c, d = self.growth
        bid, ask = self.book.bid, self.book.ask
        return Flow(self.book.idle[0] + e + a*bid//Q128 + c*ask//Q128,
                    self.book.idle[1] + u + b*bid//Q128 + d*ask//Q128)

    def legs(self, down):
        """Iterate the actual reverse or forward tick path from current slot0."""
        p = self.pool.sqrt
        lo, mid, hi = (q for q, _ in self.pool.ticks)
        if down:
            if p > mid:
                yield p, mid, self.book.ask, 2
                p = mid
            if p > lo:
                yield p, lo, self.book.bid, 0
        else:
            if p < mid:
                yield p, mid, self.book.bid, 0
                p = mid
            if p < hi:
                yield p, hi, self.book.ask, 2

    def settle(self, amount, fee, down):
        """Fully fill an exact input or reject. Accounting is in raw tokens."""
        if type(amount) is not int or not 0 < amount <= MAX_DELTA:
            raise ValueError("invalid exact input")
        out, after = self.pool.swap(amount, fee, down)
        if out > MAX_DELTA:
            raise NoLiquidity("settlement overflow")
        left, growth = amount, list(self.growth)
        for s, t, L, base in self.legs(down):
            if not left:
                break
            if not L:
                continue
            net = net_to_edge(s, t, L, down)
            need = up(net * PIP, PIP - fee)
            spent = min(left, need)
            paid = spent - (net if spent == need else spent*(PIP-fee)//PIP)
            growth[base + int(not down)] += paid * Q128 // L
            left -= spent
        if left:
            raise ArithmeticError("settlement and tick accounting disagree")
        return out, replace(self, pool=after, growth=tuple(growth))
