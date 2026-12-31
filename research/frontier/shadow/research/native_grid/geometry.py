"""One mint, one exact-input swap, one full burn on MizanSplitBookManager.

All pairs are (ETH wei, USDC micros). Only two adjacent positions are present,
each one spacing wide. The initial price is exactly their common tick. No
protocol fee, prior fee growth owed, third-party liquidity, dust position, gas
or hook overrides. The supplied fee is the final fee in pips. Updating the
book, anchor checks and moving an empty pool to the seam are outside this model.
"""
from dataclasses import dataclass, field

from ..continuation.amm import NoLiquidity, PIP, Pool, Q96, sqrt_at_tick

SPACING = 10
Q128 = 1 << 128
MAX_DELTA = (1 << 127) - 1
# Compressed tick indices -88728 through 88727. Both walls touch the seam.
MAX_PER_TICK = (Q128 - 1) // (887272 // SPACING - (-887272 // SPACING) + 1)
Pair = tuple[int, int]


def _ceil(n, d):
    return (n + d - 1) // d


def _eth(lo, hi, liquidity, up=False):
    n, d = liquidity * Q96 * (hi - lo), lo * hi
    return _ceil(n, d) if up else n // d


def _usdc(lo, hi, liquidity, up=False):
    n = liquidity * (hi - lo)
    return _ceil(n, Q96) if up else n // Q96


@dataclass(frozen=True, slots=True)
class Quote:
    """Fees are in the input currency. Burn excludes fees. Dust stays in the pool."""

    out: int
    pool: Pool
    gross_fee: int
    growth_x128: int
    earned_fee: int
    burn: Pair
    after: Pair
    dust: Pair


@dataclass(frozen=True, slots=True)
class Book:
    tick: int
    before: Pair
    pool: Pool = field(init=False)
    mint: Pair = field(init=False)
    idle: Pair = field(init=False)

    def __post_init__(self):
        if type(self.tick) is not int or self.tick % SPACING:
            raise ValueError("unaligned seam")
        if (type(self.before) is not tuple or len(self.before) != 2 or
                any(type(v) is not int or not 0 <= v < 1 << 256 for v in self.before)):
            raise ValueError("expected two unsigned raw balances")
        eth, usdc = self.before
        lo, s, hi = (sqrt_at_tick(self.tick + d) for d in (-SPACING, 0, SPACING))
        # ceil(L*n/d) <= wallet iff L <= floor(wallet*d/n).
        ask = eth * s * hi // (Q96 * (hi - s))
        bid = usdc * Q96 // (s - lo)
        if bid + ask > MAX_PER_TICK:
            raise ValueError("joint maximum exceeds shared tick liquidity limit")
        mint = _eth(s, hi, ask, True), _usdc(lo, s, bid, True)
        if max(mint) > MAX_DELTA:
            raise ValueError("mint exceeds signed settlement limit")
        idle = eth - mint[0], usdc - mint[1]
        if min(idle) < 0:
            raise ArithmeticError("unfunded mint")
        tape = ((lo, bid), (s, ask - bid), (hi, -ask))
        object.__setattr__(self, "pool", Pool(s, ask, tape))
        object.__setattr__(self, "mint", mint)
        object.__setattr__(self, "idle", idle)

    @property
    def bid(self) -> int:
        return self.pool.ticks[0][1]

    @property
    def ask(self) -> int:
        return self.pool.liquidity

    def cap(self, fee: int, zero_for_one: bool) -> int:
        """Gross input reaching the outer tick exactly. Zero for an empty wall."""
        if type(fee) is not int or not 0 <= fee < PIP or type(zero_for_one) is not bool:
            raise ValueError("invalid fee or swap direction")
        s = self.pool.sqrt
        net = (_eth(self.pool.ticks[0][0], s, self.bid, True) if zero_for_one
               else _usdc(s, self.pool.ticks[2][0], self.ask, True))
        return _ceil(net * PIP, PIP - fee)

    def burn(self, sqrt: int) -> Pair:
        """Principal returned by two independent removals. Floor each separately."""
        return principal(self.pool.ticks, self.bid, self.ask, sqrt)

    def quote(self, amount: int, fee: int, zero_for_one: bool) -> Quote:
        """Full input only. Zero means burn immediately, including rounding loss."""
        if type(amount) is not int or amount < 0:
            raise ValueError("expected unsigned integer input")
        if amount > self.cap(fee, zero_for_one) or amount > MAX_DELTA:
            raise NoLiquidity("full input exceeds wall or signed balance limit")
        out, post = self.pool.swap(amount, fee, zero_for_one)
        burn = self.burn(post.sqrt)
        # Only one nonzero swap step, including when amount equals the cap.
        # The fee rounds up. Fee growth and then collection each round down.
        gross = amount - amount * (PIP - fee) // PIP
        active = self.bid if zero_for_one else self.ask
        growth = gross * Q128 // active if gross else 0
        earned = growth * active // Q128
        i = 0 if zero_for_one else 1
        fees = (earned, 0) if zero_for_one else (0, earned)
        flow = (amount, -out) if zero_for_one else (-out, amount)
        # The traded wall alone returns the newly acquired input. Its principal
        # plus earned fee must fit the same signed modifyLiquidity delta.
        acquired = (_eth(post.sqrt, self.pool.sqrt, active) if zero_for_one
                    else _usdc(self.pool.sqrt, post.sqrt, active))
        if max(out, acquired + earned) > MAX_DELTA:
            raise NoLiquidity("swap or burn exceeds signed balance limit")
        after = tuple(self.idle[j] + burn[j] + fees[j] for j in (0, 1))
        dust = tuple(self.before[j] + flow[j] - after[j] for j in (0, 1))
        if min(*after, *dust) < 0 or dust[i] < gross - earned or max(after) >= 1 << 256:
            raise ArithmeticError("inconsistent wallet, principal or fee accounting")
        return Quote(out, post, gross, growth, earned, burn, after, dust)


def fund(tick: int, eth: int, usdc: int) -> Book:
    """Fund both independent maxima or reject if the shared seam cannot hold them."""
    return Book(tick, (eth, usdc))


def principal(ticks, bid, ask, sqrt: int) -> Pair:
    lo, s, hi = (p for p, _ in ticks)
    if type(sqrt) is not int or not lo <= sqrt <= hi:
        raise ValueError("burn price outside book")
    b, a = min(sqrt, s), max(sqrt, s)
    eth = _eth(b, s, bid) + _eth(a, hi, ask)
    usdc = _usdc(lo, b, bid) + _usdc(s, a, ask)
    return eth, usdc
