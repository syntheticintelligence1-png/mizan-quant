"""Certify entire integer fee intervals against hidden exact-input parents."""
from dataclasses import dataclass
from functools import cache

from .amm import PIP, Pool
from .frontier import Action, Flow, Stage, ZERO
from .router import Route


@dataclass(frozen=True, slots=True)
class Book:
    """One hidden order. Activation cost is in output units."""
    routes: tuple[Route, ...]
    cost: int

    def __post_init__(self):
        if (not self.routes or self.routes[0].x != 0 or
                any(r.x < 0 or type(r.x) is not int for r in self.routes) or
                any(a.x > b.x for a, b in zip(self.routes, self.routes[1:])) or
                type(self.cost) is not int or self.cost < 0):
            raise ValueError("expected sorted cuts starting at zero and nonnegative cost")


@dataclass(frozen=True, slots=True)
class Offer:
    fee: int
    cap: int  # raw input, for this side only


@dataclass(frozen=True, slots=True)
class DirectOffer:
    margin: int
    cap: int


@dataclass(frozen=True, slots=True)
class Cell:
    low: int
    high: int
    inputs: tuple[int, ...]


def _values(book, cap, out):
    # A trader may walk away. Equal scores favor less MIZAN allocation.
    result = {0: 0}
    for r in book.routes:
        if r.x > cap:
            break
        if r.net is None:
            continue
        if not r.x:
            result[0] = max(result[0], r.net)
        else:
            result[r.x] = r.net + out(r.x) - book.cost
    return result


def _winner(values):
    return max(values, key=lambda x: (values[x], -x))


def settle(pool, buy_eth, book, offer):
    if offer is None:
        return ZERO

    @cache
    def out(x):
        return pool.swap(x, offer.fee, buy_eth)[0]

    x = _winner(_values(book, offer.cap, out))
    if not x:
        return ZERO
    return Flow(x, -out(x)) if buy_eth else Flow(-out(x), x)


def cells(pool: Pool, buy_eth: bool, books, cap, low=50, high=50_000):
    """Maximal constant-allocation cells over all fee pips in [low, high].

    On one band, every cut's net output is nonincreasing in its fee.
    A winner at high that beats each *other* cut at low is certified on
    the entire interval. Otherwise bisect. No monotonicity of the winning
    size, no derivative approximation and no tolerance at a one-unit tie.
    """
    if (pool.ticks or not pool.liquidity or type(buy_eth) is not bool or
            any(type(x) is not int for x in (cap, low, high)) or
            not 0 < cap or not 0 <= low <= high < PIP):
        raise ValueError("need active single band, positive cap and valid pip range")
    pool.swap(cap, low, buy_eth)
    books = tuple(books)

    def endpoint(fee):
        @cache
        def out(x):
            return pool.swap(x, fee, buy_eth)[0]
        return tuple(_values(b, cap, out) for b in books)

    result = []

    def partition(lo, hi, left, right):
        xs = tuple(map(_winner, right))
        if lo == hi or all(
                (r[x], -x) >= (v, -y)
                for l, r, x in zip(left, right, xs)
                for y, v in l.items() if y != x):
            if result and result[-1].inputs == xs:
                lo = result.pop().low
            result.append(Cell(lo, hi, xs))
            return
        mid = (lo + hi) // 2
        partition(lo, mid, left, endpoint(mid))
        partition(mid + 1, hi, endpoint(mid + 1), right)

    partition(low, high, endpoint(low), endpoint(high))
    return tuple(result)


@dataclass(frozen=True, slots=True)
class Side:
    offer: Offer | DirectOffer | None
    flows: tuple[Flow, ...]
    reserve: Flow


def side_menu(pool, buy_eth, books, caps, low=50, high=50_000):
    """Keep the largest pip in every cell. This weakly improves both assets."""
    books = tuple(books)
    choices = [Side(None, (ZERO,) * len(books), ZERO)]
    if books:
        for cap in sorted(set(caps)):
            for c in cells(pool, buy_eth, books, cap, low, high):
                if not any(c.inputs):
                    continue
                offer = Offer(c.high, cap)
                out = pool.swap(cap, offer.fee, buy_eth)[0]
                reserve = Flow(0, out) if buy_eth else Flow(out, 0)
                flows = tuple(settle(pool, buy_eth, b, offer) for b in books)
                choices.append(Side(offer, flows, reserve))
    return tuple(choices)


def combine(bids, asks, weights):
    """Commit both sides jointly. Each side's orders occupy contiguous rows."""
    actions, offers = [], {"idle": (None, None)}
    for i, bid in enumerate(bids):
        for j, ask in enumerate(asks):
            if bid.offer is None and ask.offer is None:
                continue
            name = f"{i}/{j}"
            reserve = bid.reserve.after(ask.reserve)
            actions.append(Action(name, bid.flows + ask.flows, reserve))
            offers[name] = (bid.offer, ask.offer)
    return Stage(tuple(weights), tuple(actions)), offers
