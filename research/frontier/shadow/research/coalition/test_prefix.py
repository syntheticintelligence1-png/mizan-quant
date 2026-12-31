from unittest import TestCase
from .prefix import Compiler, floor_fee
from .prefix_queue import replay
from ..native_grid.replay import won,dataset
from ..native_grid.inverse import MAX_FEE


class PrefixTests(TestCase):
    def test_probe_floor_and_budget(self):
        for rows in (won(),dataset(),won()+dataset()):
            c=Compiler(True,lambda q,t:1540)
            posted=[]
            def add(q,h):
                p=c(q,h)
                posted.append(p)
                return p
            r=replay(rows,transform=add)
            live=[v for v in r['new_ledger'] if v['cycle']['end_sqrt']]
            for p,v in zip(posted,live,strict=True):
                q=p.live.original
                for down in [True,False]:
                    f=floor_fee(p.position.pool.sqrt,down,q.anchors.oracle,q.anchors.median)
                    for micros in (1,10**6,100*10**6,500*10**6):
                        x=q.market.amount(down,micros)
                        t=p.audit(down,x)
                        self.assertTrue(f<=t['new_fee']<=MAX_FEE)
                        if t['rule']=='prefix':
                            self.assertEqual(t['retained']+t['residue'],p.budget)
                            self.assertFalse(down)
                            self.assertGreaterEqual(t['retained'],0)

    def test_clock(self):
        for rows in (won(),dataset()):
            def execute(data):
                c=Compiler(True,lambda q,t:1540)
                r=replay(data,transform=c)
                return c.certificates,r['new_ledger']
            cert,a=execute(rows)
            other,b=execute([dict(r,p60_v3_1bp=1) for r in reversed(rows)])
            self.assertEqual(cert,other)
            self.assertEqual([r['cycle'] for r in a],[r['cycle'] for r in b])
            blk=next(r['block'] for r in a if r['cycle']['mint'])
            short=[dict(r) for r in rows if r['blk']<=blk]
            for row in short:
                if row['blk']==blk:
                    row.update(eff_gas_price_wei=10**12,eff_gas_price_gwei=1000,
                               parent_vol_usd=1,mizan_vol_usd=1,pool_dUSDC=1)
            self.assertEqual(cert,execute(short)[0])

    def test_binding_budget(self):
        for rows in (won(),dataset()):
            c=Compiler(True,lambda q,t:1540)
            replay(rows,transform=c)
            cert,=c.certificates
            cleared=[r for r in cert['records'] if r['slack']>=0]
            t=cert['budget']
            self.assertGreater(t,0)
            self.assertTrue(all(r['slack']>=t for r in cleared))
            self.assertTrue(any(r['slack']==t for r in cleared))
            for r in cleared:
                self.assertGreater(r['output']-t+r['residual']-r['gas']*r['units'],r['outside'])
