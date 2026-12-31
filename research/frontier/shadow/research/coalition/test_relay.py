import random
import unittest
from .queue import replay
from .relay import allowance, first_post, SAVING, PIP, Q96, WEI
from ..native_grid.replay import dataset, won
from ..continuation.amm import Pool


class RelayTests(unittest.TestCase):
    def test_allowance(self):
        self.assertEqual(allowance(Q96,1,1),0)
        with self.assertRaises(ValueError):
            allowance(0,1,1)
        rng=random.Random(15001)
        count=0
        for _ in range(10000):
            s=rng.randrange(1<<80,1<<83)
            L=rng.randrange(1,1<<64)
            mark=(WEI*s*s)//Q96**2
            gas=rng.randrange(1,10**9)
            cap=allowance(s,gas,mark)
            f=rng.randrange(50,50000)
            g=rng.randrange(f+1,50001)
            x=max(1,(cap+rng.randrange(-2,3))*PIP//(g-f))
            def amounts(rate):
                n=x*(PIP-rate)//PIP
                z=Pool(s,L).swap(x,rate,False)[1].sqrt
                growth=(x-n)*(1<<128)//L
                return n,z,growth*L//(1<<128)
            a,z,u=amounts(f)
            b,w,v=amounts(g)
            if not 0<a-b<=cap:
                continue
            count+=1
            low=s-1
            high=z+1
            def wallet(price,fee):
                eth=L*Q96*(high-price)//(price*high)
                cash=L*(price-low)//Q96+fee
                return eth*mark+cash*WEI
            self.assertLessEqual(wallet(w,v)-wallet(z,u),SAVING*gas*mark)
        self.assertGreater(count,1000)

    def test_pretrade(self):
        for tape in (won(),dataset(),won()+dataset()):
            a=replay(tape,transform=first_post())['new_ledger']
            b=replay([dict(r,p60_v3_1bp=2) for r in reversed(tape)],
                     transform=first_post())['new_ledger']
            self.assertEqual([r['cycle'] for r in a],[r['cycle'] for r in b])
            first=next(r for r in a if r['cycle']['mint'])
            clean=replay([r for r in tape if r['blk']<=first['block']],transform=first_post())
            self.assertEqual(clean['new_ledger'][-1],first)
            for row in a:
                info=row['cycle'].get('audit',{})
                if info.get('rule')=='relay':
                    self.assertIs(row,first)
                    self.assertEqual(info['new_fee'],info['prior']['floor'])
                    self.assertLessEqual(info['net_extra'],info['net_limit'])
                    self.assertLessEqual(info['cost_numerator'],info['budget_numerator'])

    def test_live_switch(self):
        rows=replay(won(),transform=first_post())['new_ledger']
        first=next(r for r in rows if r['cycle']['mint'])
        q=first['cycle']['audit']
        self.assertEqual((q['rule'],q['net_limit'],q['net_extra']),('relay',1942,753))
        self.assertEqual(q['debit'],0)
