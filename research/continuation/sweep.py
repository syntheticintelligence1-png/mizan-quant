"""Output-sensitive intersection of two-asset funding staircases."""

from bisect import bisect_left, bisect_right
from itertools import groupby
from typing import NamedTuple


class Label(NamedTuple):
    eth: int
    cash: int
    score: int


def pareto(labels):
    """Union of alternatives. Drop points weakly dominated in all axes."""
    ordered = sorted(set(labels), key=lambda p: (p.eth, p.cash, -p.score))
    keys = sorted({p.cash for p in ordered})
    best = [None] * (len(keys) + 1)
    result = []
    for p in ordered:
        pos = i = bisect_left(keys, p.cash) + 1
        while i and (best[i] is None or best[i] < p.score):
            i -= i & -i
        if i:
            continue
        result.append(p)
        i = pos
        while i < len(best):
            if best[i] is None or p.score > best[i]:
                best[i] = p.score
            i += i & -i
    return tuple(result)


class _Steps:
    """Fenwick index of live breakpoints and signed changes in value.

    Counts and changes are separate. The first feasible value can be zero
    or negative. Internal indices are one-based.
    """

    def __init__(self, keys):
        self.keys = sorted(set(keys))
        self.count = [0] * (len(self.keys) + 1)
        self.delta = self.count.copy()
        self.size = 0

    def add(self, key, count, delta):
        self.size += count
        i = bisect_left(self.keys, key) + 1
        while i < len(self.count):
            self.count[i] += count
            self.delta[i] += delta
            i += i & -i

    def prefix(self, key):
        i = bisect_right(self.keys, key)
        n = v = 0
        while i:
            n += self.count[i]
            v += self.delta[i]
            i -= i & -i
        return n, v

    def at(self, rank):
        """Key at a one-based rank, counting duplicates."""
        if not 1 <= rank <= self.size:
            raise IndexError(rank)
        i = 0
        bit = 1 << (len(self.keys).bit_length() - 1)
        while bit:
            j = i + bit
            if j < len(self.count) and self.count[j] < rank:
                rank -= self.count[j]
                i = j
            bit >>= 1
        return self.keys[i]


def _raise(child, total, y, score, end):
    """Raise a suffix by max. Return the exact changed interval, if any."""
    n, old = child.prefix(y)
    if n and old >= score:
        return None

    def change(key, count, delta):
        child.add(key, count, delta)
        total.add(key, count, delta)

    # Remove swallowed jumps before inserting the new one. Keeping 'level'
    # separately preserves the absolute height of the first surviving jump.
    level = old
    stop = end
    while child.size > n:
        key = child.at(n + 1)
        jump = child.prefix(key)[1] - old
        level += jump
        if level > score:
            change(key, 0, level - score - jump)
            stop = min(stop, key)
            break
        change(key, -1, -jump)
        if level == score:
            stop = key
    exists = n and child.at(n) == y
    change(y, 0 if exists else 1, score - old)
    return y, stop


def intersect(branches):
    """Max of requirements and sum of scores, without enumerating policies.

    Each branch supplies alternative labels. A choice must be feasible in
    every branch. Sweep ETH in batches, raising each branch's cash staircase.
    Once all branches are feasible, their sum strictly increases at every
    distinct surviving cash breakpoint. Emit only where that sum just rose.
    """
    branches = tuple(tuple(b) for b in branches)
    if not branches:
        return (Label(0, 0, 0),)
    if any(not b for b in branches):
        return ()
    children = [_Steps(p.cash for p in b) for b in branches]
    events = sorted((p.eth, j, p.cash, -p.score)
                    for j, b in enumerate(branches) for p in b)
    total = _Steps(y for _, _, y, _ in events)
    end = total.keys[-1] + 1
    result = []
    minima = _Steps(total.keys)
    for x, batch in groupby(events, key=lambda e: e[0]):
        changed = []
        for _, j, y, neg in batch:
            c = children[j]
            first = c.at(1) if c.size else None
            interval = _raise(c, total, y, -neg, end)
            if interval is None:
                continue
            if first is None or y < first:
                if first is not None:
                    minima.add(first, -1, 0)
                minima.add(y, 1, 0)
            changed.append(interval)
        if minima.size < len(children):
            continue
        floor = minima.at(minima.size)
        for lo, hi in sorted(changed):
            y = max(floor, lo)
            while y < hi:
                rank = total.prefix(y - 1)[0] + 1
                if rank > total.size:
                    break
                key = total.at(rank)
                if key >= hi:
                    break
                result.append(Label(x, key, total.prefix(key)[1]))
                y = key + 1
            floor = max(floor, hi)
    return tuple(result)
