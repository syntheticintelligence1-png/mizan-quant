"""Discrete exact-input splits across independent venues, in raw token units."""

from collections.abc import Callable
from dataclasses import dataclass

Rival = tuple[str, Callable[[int], int | None], int]
Leg = tuple[str, int, int]


@dataclass(frozen=True, slots=True)
class Route:
    """MIZAN input, residual net output, and (venue, input, gross output) legs."""

    x: int
    net: int | None
    legs: tuple[Leg, ...]


def build_book(total: int, steps: int, rivals: tuple[Rival, ...]) -> tuple[Route, ...]:
    """Optimize all residual routes on a cumulative grid, including both endpoints.

    Cut i is floor(total * i / steps). MIZAN gets the prefix up to i. Each
    rival in name order takes the difference between successive chosen cuts,
    possibly zero. This fixes which leg receives a rounding unit and conserves
    the entire input. Repeated cuts still yield repeated rows in the result.

    Quotes must be independent at a frozen state. A positive leg pays one
    activation cost in output units. None excludes that size. A negative net
    is feasible. Ties favor fewer active venues, then lexicographic legs.
    MIZAN's own output and activation cost are left to the caller.
    """
    if type(total) is not int or total < 0 or type(steps) is not int or steps < 1:
        raise ValueError("expected nonnegative integer total and positive integer steps")
    names = set()
    for name, quote, gas in rivals:
        if not isinstance(name, str) or not name or name in names:
            raise ValueError("venue names must be nonempty and unique")
        if not callable(quote) or type(gas) is not int or gas < 0:
            raise ValueError("expected a quote function and nonnegative integer cost")
        names.add(name)

    grid = tuple(total * i // steps for i in range(steps + 1))
    cuts = tuple(dict.fromkeys(grid))
    # Without any venues only the empty suffix can be filled. Working backwards
    # makes suffix[j] the best route from cut j to the end using later venues.
    suffix = [Route(x, 0 if x == total else None, ()) for x in cuts]
    for name, quote, gas in sorted(rivals, key=lambda v: v[0], reverse=True):
        cache: dict[int, int | None] = {}
        current = suffix.copy()  # Skipping this venue costs nothing.
        for i, x in enumerate(cuts):
            best = suffix[i].net
            legs = suffix[i].legs
            for j in range(i + 1, len(cuts)):
                tail = suffix[j]
                if tail.net is None:
                    continue
                size = cuts[j] - x
                if size not in cache:
                    value = quote(size)
                    if value is not None and (type(value) is not int or value < 0):
                        raise ValueError(f"invalid gross output from {name}")
                    cache[size] = value
                gross = cache[size]
                if gross is None:
                    continue
                net = gross - gas + tail.net
                if best is not None and net < best:
                    continue
                candidate = ((name, size, gross),) + tail.legs
                if net == best and (len(candidate), candidate) >= (len(legs), legs):
                    continue
                best, legs = net, candidate
            current[i] = Route(x, best, legs)
        suffix = current
    by_input = dict(zip(cuts, suffix))
    return tuple(by_input[x] for x in grid)
