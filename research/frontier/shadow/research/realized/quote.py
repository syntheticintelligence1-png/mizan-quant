"""Only the scalar override changes. A probe returns no settlement deltas."""
from dataclasses import dataclass

from ..continuation.amm import NoLiquidity
from ..continuation.frontier import WEI
from ..native_grid.inverse import floor_fee
from ..native_grid.replay import difference
from ..native_grid.schedule import Schedule, whole_path_ceiling
from .cycle import Cycle, risk_cost


@dataclass(frozen=True, slots=True)
class Offer(Schedule):
    cycle: Cycle = Cycle()
    allow_repair: bool = True
    allow_credit: bool = True
    opening_only: bool = False

    def __post_init__(self):
        if self.net_eth_flow != self.cycle.eth or self.floor_only:
            raise ValueError("position and cycle disagree")

    def change(self, down, x, fee):
        _, nxt = self.position.settle(x, fee, down)
        return difference(nxt.withdrawable(), self.position.withdrawable())

    def decision(self, down, x):
        """Return fee and reserved stress cost. Only a selected cut pays it."""
        base = Schedule.quote(self, down, x)
        c, a, m, pos = self.cycle, self.anchors, self.market, self.position
        if not c.eth:
            return base, 0
        adding = (c.eth > 0) == down
        if adding:
            if not self.allow_credit or not c.available:
                return base, 0
            # Use the protected floor only if the closed proceeds cover the
            # entire adverse price displacement on collectible balances.
            fresh = (Schedule(pos, m, a).quote(down, x) if self.opening_only else
                     floor_fee(pos.pool.sqrt, down, a.oracle, a.median))
            if fresh >= base:
                return base, 0
            try:
                delta = self.change(down, x, fresh)
            except NoLiquidity:
                return base, 0
            charge = risk_cost(delta, a)
            if charge <= c.available and delta.eth * c.eth > 0:
                return fresh, charge
            return base, 0

        if not self.allow_repair or c.basis * c.eth >= 0:
            return base, 0
        floor = floor_fee(pos.pool.sqrt, down, a.oracle, a.median)
        try:
            natural = pos.pool.swap(x, floor, down)[0]
            offered = pos.pool.swap(x, base, down)[0]
        except NoLiquidity:
            return base, 0
        # Protect the open lot against a sign flip at the cheapest fee.
        if (x if down else natural) > abs(c.eth):
            return base, 0
        limit = (x * c.basis // -c.eth if down else x * c.eth // -c.basis)
        if limit <= offered:
            return base, 0
        fee = floor if natural <= limit else max(
            floor, whole_path_ceiling(pos, x, limit + 1, down) + 1)
        if fee >= base:
            return base, 0
        out = pos.pool.swap(x, fee, down)[0]
        # Do not give away a concession smaller than our estimated extra
        # activation cost. The router still decides against all rival cuts.
        if (out - offered) * (WEI if down else m.mark) < 30_000 * m.gas_wei * m.mark:
            return base, 0
        d = self.change(down, x, fee)
        if d.eth * c.eth >= 0 or abs(d.eth) > abs(c.eth):
            return base, 0
        if d.cash + c.basis * abs(d.eth) // abs(c.eth) < 0:
            return base, 0
        return fee, 0

    def quote(self, down, amount):
        return self.decision(down, amount)[0]
