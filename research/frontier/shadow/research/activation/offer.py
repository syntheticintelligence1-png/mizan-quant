"""Inventory-contingent tariff on the prior cycle offer. Exact raw-token comparisons."""
from dataclasses import dataclass
from bisect import bisect_right

from ..continuation.amm import NoLiquidity
from ..continuation.frontier import WEI
from ..native_grid.inverse import MAX_FEE, OVERRIDE_FEE_FLAG, up
from ..native_grid.schedule import Schedule, whole_path_ceiling
from ..realized.quote import Offer


def cost(gas, units, mark, down):
    return up(gas * units * mark, WEI) if down else gas * units


@dataclass(frozen=True, slots=True)
class Reserve:
    # Each scenario contains both legs' independently rounded activation costs.
    costs: tuple[tuple[int, int], ...]
    toll: int

    @classmethod
    def compile(cls, past, market, down):
        if not past or any(type(v) is not int or v <= 0 for v in past):
            raise ValueError("expected positive historical effective gas prices")
        return cls(tuple((cost(g, 115_000, market.mark, down),
                          cost(g, 85_000, market.mark, down)) for g in past),
                   cost(market.gas_wei, 85_000, market.mark, down))

    def targets(self, rival):
        # Sorted *outputs*, not sorted gas. Rounding each leg can induce ties.
        return sorted(max(0, rival - cr) + cm + 1 for cm, cr in self.costs)

    def strike(self, rival, original, flat):
        targets = self.targets(rival)
        count = bisect_right(targets, original)
        if count < 2:
            return original, count, count
        protected = count - int(flat)
        strike = max(original - self.toll, targets[protected - 1])
        return strike, count, protected


@dataclass(frozen=True, slots=True)
class Tariff:
    original: Offer
    bid: Reserve
    ask: Reserve

    @classmethod
    def post(cls, quote, past):
        return cls(quote, Reserve.compile(past, quote.market, True),
                   Reserve.compile(past, quote.market, False))

    @property
    def position(self):
        return self.original.position

    def solve(self, down, x):
        q = self.original
        fee, debit = q.decision(down, x)
        trace = dict(old_fee=fee, new_fee=fee, debit=debit, reason="protected")
        # A credit-financed concession is final. Never charge it back.
        if debit or fee == MAX_FEE:
            return trace
        try:
            old = self.position.pool.swap(x, fee, down)[0]
        except NoLiquidity:
            trace["reason"] = "over_capacity"
            return trace
        z = q.cycle.eth
        repair = z != 0 and (z > 0) != down and (x if down else old) <= abs(z)
        if repair and fee == Schedule.quote(q, down, x):
            trace["reason"] = "ordinary_repair"
            return trace
        best = 0
        for _, pool, rival_fee, eth0 in q.market.rivals:
            try:
                best = max(best, pool.swap(x, rival_fee, down == eth0)[0])
            except NoLiquidity:
                continue
        if not best or not old:
            trace["reason"] = "empty"
            return trace
        reserve = self.bid if down else self.ask
        strike, count, protected = reserve.strike(best, old, z == 0)
        trace.update(original=old, rival=best, target=strike, toll=reserve.toll,
                     cleared=count, protected=protected, output=old, reason="no_room")
        if strike >= old:
            return trace
        # The prior quote settles. A larger fee cannot exhaust more liquidity.
        ceiling = whole_path_ceiling(self.position, x, strike, down)
        if ceiling < fee:
            raise ArithmeticError("reachable target rejected by inverse")
        new = min(MAX_FEE, ceiling)
        out = self.position.pool.swap(x, new, down)[0]
        if not strike <= out <= old:
            raise ArithmeticError("fee did not satisfy reservation")
        trace.update(new_fee=new, output=out, reason="tariff" if new > fee else "rounding")
        return trace

    def audit(self, down, amount):
        return self.solve(down, amount)

    def decision(self, down, amount):
        d = self.solve(down, amount)
        return d["new_fee"], d["debit"]

    def quote(self, down, amount):
        return self.decision(down, amount)[0]

    def override(self, down, amount):
        return OVERRIDE_FEE_FLAG | self.quote(down, amount)
