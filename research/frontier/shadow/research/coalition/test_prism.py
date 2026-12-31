from random import Random
from unittest import TestCase
from ..continuation.amm import Pool, Q96
from .depth import minimum
from prism_run import evaluate,won,dataset


class Inverse(TestCase):
    def test_bruteforce(self):
        rng=Random(3492)
        for i in range(3000):
            s=rng.randrange(Q96//2,3*Q96)
            down=bool(i%2)
            edge=s-rng.randrange(1,s//2) if down else s+rng.randrange(1,s//2)
            x=rng.randint(1,42)
            y=rng.randint(1,35)
            f=rng.randint(50,50000)
            cap=rng.randint(1,120)
            goal=None
            for l in range(1,cap+1):
                paid,z=Pool(s,l).swap(x,f,down)
                if (z.sqrt>edge if down else z.sqrt<edge) and paid>=y:
                    goal=l
                    break
            self.assertEqual(minimum(s,edge,cap,x,f,y),goal)

    def test_strict_limit(self):
        for down in (True,False):
            for l in (100,101,245):
                y,z=Pool(Q96,l).swap(17,50,down)
                self.assertIsNone(minimum(Q96,z.sqrt,l,17,50,y))

    def test_domains(self):
        with self.assertRaises(ValueError):
            minimum(1,1,10,1,50,1)
        with self.assertRaises(OverflowError):
            minimum(1<<154,1<<153,10,1<<120,50,1)

    def test_causality(self):
        for data in [won(),dataset()]:
            p=evaluate(data,10)
            q=evaluate([dict(t,p60_v3_1bp=1) for t in reversed(data)],10)
            self.assertEqual(p['depths'],q['depths'])
            self.assertEqual([r['cycle'] for r in p['new_ledger']],[r['cycle'] for r in q['new_ledger']])
            blk=next(r['block'] for r in p['new_ledger'] if r['cycle']['mint'])
            short=[dict(r) for r in data if r['blk']<=blk]
            for r in short:
                if r['blk']==blk:
                    r.update(eff_gas_price_wei=10**12,eff_gas_price_gwei=1000,
                             mizan_vol_usd=1,pool_dUSDC=1,parent_vol_usd=1)
            self.assertEqual(p['depths'],evaluate(short,10)['depths'])

    def test_virtual_repair(self):
        for n in (10,20,50):
            report=evaluate(dataset(),n)
            self.assertEqual(report['depths'][0]['mode'],'limit')
            hits=[r['cycle']['audit'] for r in report['new_ledger']
                  if r['cycle'].get('audit',{}).get('rule')=='depth']
            self.assertTrue(hits)
            for audit in hits:
                d=audit['certificate']
                self.assertLess(d['depth'],d['cap'])
                self.assertGreater(audit['new_fee'],audit['prior']['new_fee'])
                self.assertGreater(d['gap'],0)
