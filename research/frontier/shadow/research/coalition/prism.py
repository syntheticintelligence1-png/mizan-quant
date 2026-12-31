from dataclasses import replace
from .depth import minimum
from ..native_grid.geometry import _eth,_usdc
from ..native_grid.portfolio import Position
from ..continuation.amm import Pool
from ..continuation.frontier import Flow
from ..native_grid.inverse import floor_fee
from ..native_grid.replay import difference
from .prefix_queue import schedule
from .prefix import Posted,interior
from .recast import Recast,clearing_budget

def resize(pos,depth,wallet):
    b=pos.book
    if bool(b.bid)==bool(b.ask) or not 0<depth<=pos.pool.liquidity or any(pos.growth):
        raise ValueError("fresh single interval required")
    s=pos.pool.sqrt
    lo,m,hi=(p for p,_ in pos.pool.ticks)
    lower,upper=(lo,m) if b.bid else (m,hi)
    if not lower<s<upper:
        raise ValueError("interior price required")
    mint=Flow(_eth(s,upper,depth,True),_usdc(lower,s,depth,True))
    if not wallet.funds(mint):
        raise ArithmeticError("insufficient principal")
    bid,ask=(depth,0) if b.bid else (0,depth)
    p=Pool(s,depth,((lo,bid),(m,ask-bid),(hi,-ask)))
    return Position(replace(b,pool=p,mint=mint,idle=difference(wallet,mint),bid=bid,ask=ask),p)

class Curve(Posted):
    def solve(self,down,x):
        p=super().solve(down,x)
        if down or p['debit']:
            return p
        a=self.live.original.anchors
        f=floor_fee(self.position.pool.sqrt,False,a.oracle,a.median)
        f=max(self.strike,f)
        if not interior(self.position,x,f):
            return p
        return dict(new_fee=f,rule="curve",debit=0)

class Prism(Recast):
    def __init__(self,compiler):
        super().__init__()
        self.compiler=compiler
        self.certs=[]

    def place(self,engine,plan,wallet,cycle,m,a,h):
        pos,after,dust=plan
        q=schedule(engine,pos,m,a,after,h)
        p=self.compiler(q,h)
        x=max((o.micros for o in h if not o.buy),default=0)
        if not x or not p.budget:
            return plan
        p.budget=clearing_budget(self.compiler.certificates[0]['records'])
        self.posted=p
        raw=p.solve(False,x)
        if raw['debit']:
            return plan
        target=interior(pos,x,raw['new_fee'])
        if not target:
            return plan
        y,edge=target
        s,l=pos.pool.sqrt,pos.pool.liquidity
        f=floor_fee(s,False,a.oracle,a.median)
        depth=minimum(s,edge,l,x,f,y)
        if depth is None or depth>=l:
            return plan
        new=resize(pos,depth,wallet)
        paid=interior(new,x,f)[0]
        assert paid>=y
        self.certs.append(dict(s=s,edge=edge,cap=l,x=x,f=f,y=y,depth=depth,paid=paid))
        if depth<=1 or (paid>y and s+x*(10**6-f)//10**6*(1<<96)//(depth-1)>=edge):
            self.certs[-1].update(mode="limit",depth=l,paid=y,f=raw['new_fee'])
            return plan
        delta=difference(new.withdrawable(),wallet)
        engine.reserve=Flow(engine.reserve.eth,new.book.idle[1])
        return new,cycle.roll(delta,a.high),delta

from ..native_grid.schedule import whole_path_ceiling
from ..continuation.amm import NoLiquidity
from .prefix import safe


class Repair(Posted):
    """Compute a fixed concession bound once from the open lot, before probing."""
    def __init__(self,source,vectors):
        super().__init__(source,0,vectors)
        o=self.live.original
        self.lot=-o.cycle.eth
        self.gap=0
        self.record=None
        b=self.position.book
        if self.lot<2 or not o.cycle.basis or bool(b.ask)==bool(b.bid):
            return
        p=self.position.pool
        a=o.anchors
        self.edge=p.ticks[int(bool(b.ask))][0]
        f=floor_fee(p.sqrt,True,a.oracle,a.median)
        try:
            ref=safe(source,True,self.lot)
            if ref['debit'] or ref['new_fee']<=f:
                return
            y,z=p.swap(self.lot,ref['new_fee'],True)
            if not y or z.sqrt<=self.edge:
                return
            v=minimum(p.sqrt,self.edge,p.liquidity,self.lot,f,y)
            if not v or v==p.liquidity:
                return
            half=self.lot//2
            gap=p.swap(half,f,True)[0]-Pool(p.sqrt,v).swap(half,f,True)[0]
            if 0<gap<1<<64:
                self.gap=gap
                self.record=dict(s=p.sqrt,edge=self.edge,cap=p.liquidity,x=self.lot,
                                 f=f,y=y,depth=v,gap=gap)
        except (NoLiquidity,OverflowError):
            return

    def solve(self,down,x):
        old=super().solve(down,x)
        if not self.gap or not down or old['debit'] or x>=self.lot:
            return old
        p=self.position.pool
        fee=old['new_fee']
        try:
            y,z=p.swap(x,fee,True)
            if y<=self.gap or z.sqrt<=self.edge:
                return old
            target=y-self.gap
            new=min(50000,whole_path_ceiling(self.position,x,target,True))
            if new<fee:
                raise ArithmeticError('lost original quote')
            paid=p.swap(x,new,True)[0]
            if not target<=paid<=y:
                raise ArithmeticError('invalid projection')
            if self.vectors is not None:
                self.vectors.add((p.sqrt,self.edge,p.liquidity,x,fee,self.gap,new,paid))
            if new==fee or not self.live.original.change(True,x,new).funds(
                    self.live.original.change(True,x,fee)):
                return old
            return dict(rule='depth',new_fee=new,debit=0,prior=old,
                        certificate=self.record,target=target)
        except NoLiquidity:
            return old
