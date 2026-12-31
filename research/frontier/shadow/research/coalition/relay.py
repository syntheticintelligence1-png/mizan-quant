"""One opening opportunity per replay. Cap the rebate using prior gas only."""
from .rent import Dual, transform as dual
from ..continuation.amm import NoLiquidity, PIP, Q96
from ..continuation.frontier import WEI

# Nonzero to nonzero versus zero to nonzero, before any cold-read credit.
SAVING = 20000 - 2900


def allowance(root, gas, mark):
    """Raw USDC net-input difference permitted on a single USDC-in step."""
    if min(root, gas, mark) <= 0:
        raise ValueError("positive opening state required")
    wei = SAVING * gas - (2*WEI+mark-1)//mark
    return max(0, wei * root**2 // Q96**2 - 1)


class Opening(Dual):
    __slots__ = ()

    def solve(self, down, x):
        old = super().solve(down, x)
        q = self.live.original
        p = self.position
        if (down or old['rule'] != 'transport' or old['debit'] or q.cycle.eth or any(p.growth)
                or old['residual'] or old['reference_rule'] != 'center'
                or p.pool.sqrt != p.book.pool.sqrt or not 0 < p.pool.liquidity < 1<<64
                or bool(p.book.bid) == bool(p.book.ask)):
            return old
        m = q.market
        ceiling, f = old['new_fee'], old['floor']
        c = allowance(p.pool.sqrt, m.gas_wei, m.mark)
        n = x * (PIP-f)//PIP
        diff = n - x * (PIP-ceiling)//PIP
        edge = p.pool.ticks[1+int(bool(p.book.ask))][0]
        if not 0 < diff <= c or n*Q96 >= (edge-p.pool.sqrt)*p.pool.liquidity:
            return old
        try:
            out = p.pool.swap(x, f, False)[0]
            before = q.change(False, x, ceiling)
            after = q.change(False, x, f)
        except NoLiquidity:
            return old
        budget = SAVING * m.gas_wei * m.mark
        loss = before.gain(m.mark)-after.gain(m.mark)
        if loss > budget:
            raise ArithmeticError("withdrawal bound exceeded")
        return dict(rule='relay',prior=old,new_fee=f,final_output=out,debit=0,
                    cost_numerator=loss,budget_numerator=budget,net_limit=c,
                    net_extra=diff,edge=edge)


def first_post():
    """The quote factory runs once per observed block with a live position.
    Consume eligibility on the first such block even if the auction is lost.
    """
    first = True
    def wrap(q):
        nonlocal first
        if not first:
            return dual(q)
        first = False
        return Opening(q.live, q.template, q.residual, q.previous)
    return wrap
