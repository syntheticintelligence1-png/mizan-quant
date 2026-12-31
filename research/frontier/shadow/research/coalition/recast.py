"""Recycle collectible quote fees into one displacement-triggered remint."""
from copy import copy
from .clearing import clearing_budget
from .prefix_queue import trial, ROLL, WEI
from ..native_grid.inverse import price_x8
from ..native_grid.geometry import Q128
from ..continuation.amm import NoLiquidity


class Recast:
    def __init__(self):
        self.posts = 0
        self.records = []

    def observe(self, position):
        self.posts += 1

    def __call__(self, engine, wallet, cycle, market, anchors, history, position):
        if self.posts != 1 or cycle.eth >= 0 or anchors.oracle != anchors.median:
            return
        b = position.book
        upper = position.pool.ticks[1 + int(bool(b.ask))][0]
        if anchors.low <= price_x8(upper):
            return
        _, lower_fee, _, upper_fee = position.growth
        earned = lower_fee*b.bid//Q128 + upper_fee*b.ask//Q128
        hurdle = ROLL * market.gas_wei * market.mark
        if earned * WEI < hurdle:
            return
        proposal = copy(engine)
        try:
            plan = trial(proposal, wallet, cycle, market, anchors, history)
        except NoLiquidity:
            return
        next_book = plan[0].book
        if not (bool(next_book.ask) ^ bool(next_book.bid)) or next_book.idle[1] < b.idle[1]:
            return
        engine.template = proposal.template
        self.records.append(dict(earned=earned, hurdle=hurdle, root=next_book.pool.sqrt))
        return plan

from .prefix import Posted, interior
from ..native_grid.inverse import floor_fee

class Reopened(Posted):
    def solve(self, down, x):
        old = super().solve(down, x)
        if down or old['debit']:
            return old
        o = self.live.original
        a = o.anchors
        f = floor_fee(self.position.pool.sqrt, down, a.oracle, a.median)
        trial_out = interior(self.position,x,f)
        if trial_out is None or f >= old['new_fee']:
            return old
        delta = o.change(False,x,f)
        if delta.gain(o.market.mark) <= 0:
            return old
        return dict(rule='reopen', prior=old, new_fee=f, debit=0)
