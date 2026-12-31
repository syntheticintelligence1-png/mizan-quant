"""Immutable concentrated-liquidity pools for offline, full-fill exact-input routing.

Prices are Q64.96 square roots of token1/token0 in raw units. Each boundary
is (sqrtPriceX96, signed liquidity change when travelling up). Supply every
swap-step boundary to reproduce rounding, including zero-change boundaries
when required. An empty tape assumes constant liquidity over the price domain.
For a single finite band, pass ((lower, L), (upper, -L)) and active liquidity L
inside the band. This models curve arithmetic only. It assumes no protocol
surcharge and excludes settlement balance limits and partial fills.
"""
from bisect import bisect_left, bisect_right
from dataclasses import dataclass
from decimal import Context, Decimal, localcontext

Q96 = 1 << 96
PIP = 1_000_000
_MAX = (1 << 256) - 1


class NoLiquidity(ValueError):
    """The current tape cannot settle the entire requested input."""


def _ceil(n: int, d: int) -> int:
    return (n + d - 1) // d


def _tick_powers() -> tuple[int, ...]:
    # Independent Q128.128 table of reciprocal square-root powers. Rounding
    # each power first matters at the largest ticks, even at Q96 precision.
    with localcontext(Context(prec=100)):
        base = Decimal("1.0001").sqrt()
        return tuple(round(Decimal(1 << 128) / base ** (1 << i)) for i in range(20))


_POWERS = _tick_powers()


def sqrt_at_tick(tick: int) -> int:
    """Fixed-point tick conversion with Q128 truncation and final Q96 ceiling."""
    if type(tick) is not int or abs(tick) > 887272:
        raise ValueError("tick outside the supported range")
    ratio = 1 << 128
    for i, factor in enumerate(_POWERS):
        if abs(tick) & (1 << i):
            ratio = ratio * factor >> 128
    if tick > 0:
        ratio = _MAX // ratio
    return _ceil(ratio, 1 << 32)


_MIN_SQRT = sqrt_at_tick(-887272)
_MAX_SQRT = sqrt_at_tick(887272)


def _advance(s: int, liquidity: int, net: int, down: bool) -> int:
    if not down:
        return s + net * Q96 // liquidity
    scale = liquidity * Q96
    denominator = scale + net * s
    if denominator > _MAX:
        # Match the integer reciprocal branch when the product cannot fit.
        return _ceil(scale, scale // s + net)
    return _ceil(scale * s, denominator)


@dataclass(frozen=True, slots=True)
class Pool:
    """At an exact boundary, below=True means liquidity on the lower side."""

    sqrt: int
    liquidity: int
    ticks: tuple[tuple[int, int], ...] = ()
    below: bool = False

    def __post_init__(self):
        if type(self.sqrt) is not int or not _MIN_SQRT <= self.sqrt < _MAX_SQRT:
            raise ValueError("invalid Q96 price")
        if type(self.liquidity) is not int or not 0 <= self.liquidity < 1 << 128:
            raise ValueError("invalid active liquidity")
        if type(self.ticks) is not tuple or type(self.below) is not bool:
            raise ValueError("expected an immutable tape and a boolean side")
        last = _MIN_SQRT - 1
        prefix = minimum = maximum = current = 0
        at_boundary = False
        for item in self.ticks:
            if type(item) is not tuple or len(item) != 2:
                raise ValueError("each boundary must be a (price, delta) tuple")
            price, delta = item
            if type(price) is not int or not last < price <= _MAX_SQRT:
                raise ValueError("boundary prices must increase strictly")
            if type(delta) is not int or not -(1 << 127) <= delta < 1 << 127:
                raise ValueError("invalid liquidity change")
            last = price
            prefix += delta
            minimum, maximum = min(minimum, prefix), max(maximum, prefix)
            at_boundary |= price == self.sqrt
            if price < self.sqrt or (price == self.sqrt and not self.below):
                current = prefix
        if self.below and not at_boundary:
            raise ValueError("below requires an exact boundary")
        base = self.liquidity - current
        if base + minimum < 0 or base + maximum >= 1 << 128:
            raise ValueError("tape implies negative or overflowing liquidity")

    def swap(self, amount: int, fee: int, zero_for_one: bool) -> tuple[int, "Pool"]:
        """Return raw output and new pool. Fee is in pips and applies per step.

        A failed quote leaves the original snapshot intact. Fees remain outside
        the active curve, so the caller accounts for the full gross token input.
        """
        if type(amount) is not int or not 0 <= amount < 1 << 255:
            raise ValueError("expected a nonnegative exact input")
        if type(fee) is not int or not 0 <= fee < PIP:
            raise ValueError("fee must be in [0, 1000000) pips")
        if type(zero_for_one) is not bool:
            raise ValueError("direction must be boolean")
        if amount == 0:
            return 0, self

        s, active, below = self.sqrt, self.liquidity, self.below
        down, keep, out = zero_for_one, PIP - fee, 0
        # Index of the first boundary whose liquidity change is still pending.
        pos = bisect_left(self.ticks, (s,)) if below else bisect_right(self.ticks, (s, 1 << 127))
        while amount:
            i = pos - 1 if down else pos
            net = amount * keep // PIP
            cross = False
            if 0 <= i < len(self.ticks):
                target, change = self.ticks[i]
                gap = abs(target - s)
                needed = (_ceil(active * Q96 * gap, s * target) if down
                          else _ceil(active * gap, Q96))
                cross = net >= needed
            if cross:
                # Includes zero-cost transitions through empty intervals and
                # reversal immediately after landing on a boundary.
                end = target
                amount -= _ceil(needed * PIP, keep)
            elif active:
                end = _advance(s, active, net, down)
                amount = 0
            else:
                raise NoLiquidity("requested input exceeds the available ranges")
            if not _MIN_SQRT <= end < _MAX_SQRT:
                raise NoLiquidity("requested input exceeds the price domain")
            out += (active * (s - end) // Q96 if down
                    else active * Q96 * (end - s) // (s * end))
            if cross:
                active += -change if down else change
                pos += -1 if down else 1
                below = down
            elif end != s:
                below = False
            s = end
        return out, Pool(s, active, self.ticks, below)
