"""Symbolic backtest for every equal-value initial split in an integer interval."""
from dataclasses import dataclass
from itertools import pairwise

from .frontier import Flow, WEI, ZERO


@dataclass(frozen=True, slots=True)
class Band:
    start: int
    stop: int
    delta: Flow = ZERO
    fills: int = 0
    volume: int = 0

    def metrics(self):
        return self.delta, self.fills, self.volume


def lock(policy, t, bands, first_mark):
    return tuple((lo, hi, name, band)
                 for band in bands
                 for lo, hi, name in policy.capital_path(
                     first_mark, band.delta, band.start, band.stop, t))


def execute(locked, fill_by_name, first_mark):
    """Apply one order to precommitted intervals. Coalesce equivalent histories."""
    bands = []
    for lo, hi, name, previous in locked:
        d = fill_by_name(name)
        offset = previous.delta.after(d)
        if not Flow(lo * WEI // first_mark, lo).after(offset).funds(ZERO):
            raise ArithmeticError("insolvent lower endpoint")
        new = Band(lo, hi, offset, previous.fills + (d != ZERO),
                   previous.volume + abs(d.cash))
        if bands and bands[-1].stop == lo and bands[-1].metrics() == new.metrics():
            new = Band(bands.pop().start, hi, *new.metrics())
        bands.append(new)
    return tuple(bands)


def compare(short, long, mark):
    """Align final bands exactly. Keep gains in integer numerators."""
    ends = sorted({p.start for p in short + long} | {short[-1].stop})
    i = j = 0
    for lo, hi in pairwise(ends):
        if lo == short[i].stop:
            i += 1
        if lo == long[j].stop:
            j += 1
        a, b = short[i], long[j]
        yield lo, hi, a, b, b.delta.gain(mark) - a.delta.gain(mark)
