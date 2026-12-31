"""Recover a funded roll's residual via curvature and price partial repairs by area."""
from .prism import Prism, Repair, Curve, Pool, resize, minimum, floor_fee, interior
from .recast import WEI


def area(half, full):
    """Simpson mean of the virtual shortfall, sampled at 0, floor(lot/2), lot."""
    if min(half,full) < 0:
        return 0
    mean = (4*half+full)//6
    return mean if mean < 1<<64 else 0


class Integral(Repair):
    def __init__(self,source,vectors):
        super().__init__(source,vectors)
        if not self.record:
            return
        r = self.record
        f, x = r['f'], r['x']
        p = self.position.pool
        full = p.swap(x,f,True)[0] - Pool(p.sqrt,r['depth']).swap(x,f,True)[0]
        self.gap = area(self.gap,full)
        r.update(half=r['gap'],full=full,gap=self.gap)


class Arc(Prism):
    def __call__(self,engine,wallet,cycle,market,anchors,history,position):
        plan=super().__call__(engine,wallet,cycle,market,anchors,history,position)
        if not plan:
            return
        record=self.records[-1]
        residual=record['earned']-((record['hurdle']+WEI-1)//WEI)
        x=max((o.micros for o in history if not o.buy),default=0)
        if not x or residual<=0:
            return plan
        pos=plan[0]
        s,l=pos.pool.sqrt,pos.pool.liquidity
        f=floor_fee(s,False,anchors.oracle,anchors.median)
        toll=residual*10**6//x
        if not toll or f+toll>50000 or not interior(pos,x,f):
            return plan
        y,edge=interior(pos,x,f+toll)
        depth=minimum(s,edge,l,x,f,y)
        if not depth or depth>=l:
            return plan
        new=resize(pos,depth,wallet)
        paid=interior(new,x,f)[0]
        if paid!=y:
            return plan
        record.update(x=x,residual=residual,toll=toll,s=s,edge=edge,cap=l,
                      depth=depth,f=f,y=y,paid=paid)
        # Keep settlement netted when releasing principal would create a new
        # positive USDC delta. The virtual book never enters the wallet.
        return plan


from .recast import Reopened
from ..native_grid.schedule import whole_path_ceiling


class Virtual(Reopened):
    def __init__(self,source,record,vectors):
        super().__init__(source,0,None)
        self.record=record
        self.samples=vectors

    def solve(self,down,x):
        old=super().solve(down,x)
        r=self.record
        if down or old['debit'] or 'depth' not in r or x>r['x']:
            return old
        p=self.position
        fee=old['new_fee']
        if p.pool.sqrt!=r['s'] or p.pool.liquidity!=r['cap'] or fee!=r['f']:
            return old
        ref=interior(p,x,fee)
        if not ref:
            return old
        target,end=Pool(r['s'],r['depth']).swap(x,fee,False)
        if not 0<target<ref[0] or end.sqrt>=r['edge']:
            return old
        new=min(50000,whole_path_ceiling(p,x,target,False))
        paid=p.pool.swap(x,new,False)[0]
        assert fee<=new and target<=paid<=ref[0]
        if self.samples is not None:
            self.samples.add((r['s'],r['edge'],r['cap'],r['depth'],x,fee,new,paid))
        if new<=fee or not self.live.original.change(False,x,new).funds(
                self.live.original.change(False,x,fee)):
            return old
        return dict(rule='virtual',new_fee=new,debit=0,prior=old,target=target,paid=paid)
