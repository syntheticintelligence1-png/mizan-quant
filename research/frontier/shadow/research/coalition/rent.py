"""Price live trades after the prior clock commits. No parent-size or label input."""
from functools import lru_cache
from statistics import median_low
from ..continuation.amm import NoLiquidity, Pool
from ..native_grid.schedule import whole_path_ceiling
from ..native_grid.inverse import MAX_FEE
from .policy import Guarded, network
from .support import Edge
from .dual import intercept, collectible


@lru_cache(maxsize=1024)
def outside_rent(rivals, down):
    # Constant-depth reference signal, not a guarantee about unobserved ticks.
    graph = network(rivals, down, False)
    if graph is None or not graph.outside:
        return 0
    return intercept(graph.lead.a, graph.lead.b, graph.outside)


class Dual(Guarded):
    __slots__ = ()

    def solve(self, down, x):
        old = super().solve(down, x)
        fee = old['new_fee']
        if old['debit'] or fee == MAX_FEE:
            return old
        q = self.live.original
        pool = self.position.pool
        lot = q.cycle.eth
        if not lot:
            reserve = self.live.bid if down else self.live.ask
            gas = median_low(cm for cm, _ in reserve.costs)
            rent = outside_rent(q.market.rivals, down) - gas
            source = 'outside'
        elif (lot > 0) == down and old['rule'] == 'coalition' and pool.liquidity:
            maker = Edge.read('maker', Pool(pool.sqrt, pool.liquidity), fee, down, None)
            room = old["final_output"] - old["threshold"]
            rent = min(collectible(maker, old["final_output"]), room)
            source = 'own'
        else:
            return old
        ticket = rent//2
        if ticket <= 0:
            return old
        try:
            y, end = pool.swap(x, fee, down)
            if source == 'own' and any(min(pool.sqrt,end.sqrt) <= t <= max(pool.sqrt,end.sqrt)
                                       for t, _ in pool.ticks):
                return old
            if y <= 1:
                return old
            new = min(MAX_FEE, whole_path_ceiling(self.position, x, max(1,y-ticket), down))
            if new <= fee:
                return old
            paid = pool.swap(x, new, down)[0]
            if not 0 < paid < y or y-paid > ticket:
                return old
            if not q.change(down,x,new).funds(q.change(down,x,fee)):
                return old
            return dict(rule='dual', source=source, prior=old, ticket=ticket, prior_fee=fee,
                        prior_output=y, new_fee=new, final_output=paid, retained=y-paid, budget=room if lot else rent, debit=0)
        except NoLiquidity:
            return old


def transform(q):
    return Dual(q.live, q.template, q.residual, q.previous)
