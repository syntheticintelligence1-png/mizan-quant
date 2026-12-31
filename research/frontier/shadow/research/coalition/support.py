"""Exact rational certificates for direct and one-bridge rival networks."""
from dataclasses import dataclass
from fractions import Fraction as F
from functools import lru_cache

from ..continuation.amm import PIP, Q96, sqrt_at_tick


@lru_cache(maxsize=4096)
def neighbors(root, spacing):
    """Conservative next possible initialized prices. At a seam either side may be active."""
    if type(spacing) is not int or not 1 <= spacing <= 32767:
        raise ValueError("invalid tick spacing")
    lo, hi = -887272, 887272
    while lo < hi:
        mid = (lo+hi+1)//2
        if sqrt_at_tick(mid) <= root:
            lo = mid
        else:
            hi = mid-1
    t = (lo//spacing)*spacing
    left = sqrt_at_tick(max(t, -887272))
    right = sqrt_at_tick(min(t+spacing, 887272))
    return (left, left) if root == left else (left, right)


@dataclass(frozen=True, slots=True)
class Edge:
    name: str
    a: F
    b: F
    stop: F | None

    @classmethod
    def read(cls, name, pool, fee, down, spacing=1):
        """None for the original constant-depth simulator. Otherwise protect every unknown tick."""
        if (not name or type(fee) is not int or not 0 <= fee < PIP or type(down) is not bool
                or pool.ticks or pool.liquidity <= 0):
            raise ValueError("expected positive active depth and a bare slot snapshot")
        s = pool.sqrt
        h = F(s, Q96) if down else F(Q96, s)
        a = pool.liquidity*h
        b = pool.liquidity*PIP/(h*(PIP-fee))
        stop = None
        if spacing is not None:
            lo, hi = neighbors(s, spacing)
            stop = b*((F(s, lo) if down else F(hi, s))-1)
        return cls(name, a, b, stop)

    def rate(self, x=0):
        u = x if self.stop is None else min(x, self.stop)
        return self.a*self.b/(self.b+u)**2

    def bound(self, x):
        u = x if self.stop is None else min(x, self.stop)
        return self.a*u/(self.b+u) + (x-u)*self.rate(u)


@dataclass(frozen=True, slots=True)
class Support:
    lead: Edge
    outside: F

    @classmethod
    def build(cls, direct, first=(), second=()):
        """All flows are forward only. First and second share a single bridge token."""
        edges = (*direct, *first, *second)
        if (not direct or bool(first) != bool(second)
                or len({e.name for e in edges}) != len(edges)):
            raise ValueError("incomplete or repeated pools")
        leader = max(direct, key=lambda e: e.rate())
        bridge = (max(e.rate() for e in first)*max(e.rate() for e in second)
                  if first else F(0))
        other = max((e.rate() for e in direct if e != leader), default=F(0))
        return cls(leader, max(bridge, other))

    def certify(self, x):
        if type(x) is not int or x <= 0:
            raise ValueError("positive raw input required")
        if self.lead.rate(x) < self.outside:
            return None
        # For a diverted amount d, the leader loses at least d times
        # its terminal rate. The rest of the network gains at most d*outside.
        return int(self.lead.bound(x))
