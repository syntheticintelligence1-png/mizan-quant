"""Single scalar chosen against the whole outside market when its leader is certified."""
from functools import lru_cache
from ..bargain.policy import Bargain, BargainEngine
from ..continuation.amm import NoLiquidity
from ..native_grid.geometry import MAX_DELTA
from ..native_grid.inverse import MAX_FEE
from ..native_grid.schedule import whole_path_ceiling
from .support import Edge, Support


@lru_cache(maxsize=1024)
def network(rivals, down, guarded):
    if len(rivals) < 2:
        return None
    direct = []
    for name, pool, fee, eth_first in rivals:
        if not pool.liquidity or pool.ticks:
            return None
        direct.append(Edge.read(name, pool, fee, down == eth_first, 1 if guarded else None))
    return Support.build(direct)


def nearest(position, down, x, fee, original, floor, shares):
    """Minimize |shares*(Y-y) - (Y-floor)| on the attainable output lattice."""
    if not 0 < floor <= original <= MAX_DELTA or type(shares) is not int or shares <= 1:
        raise ValueError("invalid slack")
    target = original-(original-floor)//shares
    f = min(MAX_FEE, whole_path_ceiling(position, x, target, down))
    if f < fee:
        raise ArithmeticError("lost reachable output")
    best = (original-floor, fee, original)
    for trial in range(f, min(MAX_FEE, f+1)+1):
        y = position.pool.swap(x, trial, down)[0]
        if floor <= y < original:
            distance = abs(shares*(original-y)-(original-floor))
            best = min(best, (distance, trial, y))
    return best[1:]


class Coalition(Bargain):
    __slots__ = ()
    guarded = False

    def solve(self, down, x):
        base = super().solve(down, x)
        f = base["new_fee"]
        q = self.live.original
        if f == MAX_FEE or base["debit"] or not q.cycle.eth:
            return base
        graph = network(q.market.rivals, down, self.guarded)
        if graph is None:
            return base
        outside = graph.certify(x)
        if outside is None:
            return base
        c = self.live.bid if down else self.live.ask
        try:
            y = self.position.pool.swap(x, f, down)[0]
            if not 0 < y <= MAX_DELTA:
                return base
            h = c.targets(outside)
            wins = [t for t in h if t <= y]
            # Only contested auctions. Protect scenarios surviving the first pip.
            if not wins or len(wins) == len(h):
                return base
            initial_count = len(wins)
            next_out = self.position.pool.swap(x, f+1, down)[0]
            wins = [t for t in wins if t <= next_out]
            if not wins:
                return base
            selected, paid = nearest(self.position, down, x, f, y, wins[-1], len(wins)+1)
            if selected <= f:
                return base
            before = q.change(down, x, f)
            after = q.change(down, x, selected)
            if not after.funds(before):
                return base
            return dict(rule="coalition", prior_rule=base["rule"], prior_fee=f, new_fee=selected,
                        debit=0, prior_output=y, final_output=paid, threshold=wins[-1],
                        prior_wins=initial_count, wins=len(wins), leader=graph.lead.name, bound=outside,
                        guarded=self.guarded, growth=[a-b for a,b in zip(after, before)])
        except NoLiquidity:
            return base


class Guarded(Coalition):
    __slots__ = ()
    guarded = True


class CoalitionEngine(BargainEngine):
    def __init__(self, guarded=True):
        super().__init__()
        self.offer = Guarded if guarded else Coalition

    def post(self, q, past):
        b = super().post(q, past)
        return self.offer(b.live, b.template, b.residual, b.previous)
