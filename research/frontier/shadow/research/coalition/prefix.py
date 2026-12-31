"""Post one absolute ETH output charge before seeing the opening order."""
from dataclasses import replace
from .relay import first_post, Opening
from ..continuation.amm import NoLiquidity
from ..native_grid.inverse import floor_fee, MAX_FEE
from ..native_grid.schedule import whole_path_ceiling


def safe(q, down, x):
    raw = q.solve(down, x)
    a = q.live.original.anchors
    lower = floor_fee(q.position.pool.sqrt, down, a.oracle, a.median)
    if raw["new_fee"] >= lower:
        return raw
    return dict(rule="floor", prior=raw, new_fee=lower, debit=raw["debit"])


def interior(pos, x, f):
    b, p = pos.book, pos.pool
    if (bool(b.ask)==bool(b.bid) or not 1<<74 <= p.sqrt < 1<<84
            or not 0 < p.liquidity < 1<<64 or not 0 < x < 1<<48):
        return None
    edge = p.ticks[1+int(bool(b.ask))][0]
    try:
        y, end = p.swap(x, f, False)
    except NoLiquidity:
        return None
    if not 0 < y < 1<<64 or end.sqrt >= edge:
        return None
    return y, edge


def compile_budget(q, history, units):
    """At the past peak, protect every existing direct or equal-split strict win.

    For each prior gas observation and each ladder the outside network can split
    optimally. The peak leg can be alone or paired with an equal residual.
    Deduct the same maker activation assumed at dispatch. A tie loses.
    """
    peak = max((o.micros for o in history if not o.buy), default=0)
    if not peak or not isinstance(q, Opening):
        return 0, []
    prior = safe(q, False, peak)
    eligible = interior(q.position, peak, prior['new_fee'])
    if not eligible or prior['debit']:
        return 0, []
    output, _ = eligible
    m = q.live.original.market
    records = []
    for gas in sorted(set(o.gas_wei for o in history)):
        for n in (10,20,50):
            for k in (1,2):
                raw = replace(m, steps=n, gas_wei=gas).raw_book(False, k*peak)
                cut = raw.routes[n//k]
                assert cut.x == peak
                if cut.net is None:
                    continue
                outside = max(0, raw.routes[0].net or 0)
                slack = output + cut.net - outside - gas*units - 1
                records.append(dict(peak=peak, gas=gas, steps=n, multiple=k, output=output,
                                    residual=cut.net, outside=outside, units=units, slack=slack))
    t = min((r['slack'] for r in records if r['slack']>=0), default=0)
    return min(t, (1<<64)-1), records


class Posted:
    def __init__(self, q, budget, vectors):
        self.source, self.budget, self.vectors = q, budget, vectors
        self.position, self.live, self.template = q.position, q.live, q.template

    def solve(self, down, x):
        raw = safe(self.source, down, x)
        if down or not self.budget or raw["debit"]:
            return raw
        p = self.position
        f = raw['new_fee']
        prior = interior(p, x, f)
        if not prior or prior[0]<=self.budget or f>=MAX_FEE:
            return raw
        y, edge = prior
        target = y-self.budget
        fee = min(MAX_FEE, whole_path_ceiling(p,x,target,False))
        paid = p.pool.swap(x,fee,False)[0]
        if not f<=fee<=MAX_FEE or not target<=paid<=y:
            raise ArithmeticError("nonconserving projection")
        if self.vectors is not None:
            self.vectors.add((p.pool.sqrt,edge,p.pool.liquidity,x,f,self.budget,fee,paid))
        return dict(rule='prefix', prior=raw, new_fee=fee, debit=0,
                    budget=self.budget, retained=y-paid, residue=paid-target)

    def quote(self, down, x):
        return self.solve(down, x)['new_fee']

    def decision(self, down, x):
        t = self.solve(down,x)
        return t['new_fee'], t['debit']

    def audit(self, down, x):
        return self.solve(down, x)


class Compiler:
    def __init__(self, enabled, charge, vectors=None):
        self.wrap = first_post()
        self.enabled, self.charge, self.vectors = enabled, charge, vectors
        self.certificates = []

    def __call__(self, q, history):
        w = self.wrap(q)
        budget = 0
        if self.enabled and isinstance(w, Opening):
            fee = safe(w,False,max((o.micros for o in history if not o.buy),default=1))
            units = 115000 + self.charge(w,fee)
            budget, records = compile_budget(w, history, units)
            self.certificates.append(dict(budget=budget,records=records))
        return Posted(w,budget,self.vectors)
