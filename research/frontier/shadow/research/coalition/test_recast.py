from itertools import product
from unittest import TestCase
from recast_run import evaluate, won, dataset
from .clearing import clearing_budget
from ..native_grid.inverse import floor_fee, MAX_FEE


class RecastTest(TestCase):
    def test_minimum_absolute_loss(self):
        for a,b,c,limit in product(range(6),repeat=4):
            r=[dict(gas=i,multiple=2,slack=s) for i,s in enumerate([a,b,c])]
            r.extend([dict(gas=0,multiple=2,slack=a+1),dict(gas=4,multiple=1,slack=limit)])
            loss=lambda t:sum(abs(x-t) for x in (a,b,c))
            self.assertEqual(clearing_budget(r),min(range(limit+1),key=loss))
        self.assertEqual(clearing_budget([]),0)

    def test_labels_and_order(self):
        for rows in [won(), dataset()]:
            a=evaluate(rows,10)
            b=evaluate([dict(row,p60_v3_1bp=1) for row in reversed(rows)],10)
            for k in ('recast','bids'):
                self.assertEqual(a[k],b[k])
            self.assertEqual([r['cycle'] for r in a['new_ledger']],[r['cycle'] for r in b['new_ledger']])

    def test_blind_mint(self):
        rows=won()
        full=evaluate(rows,10)
        self.assertEqual(len(full['recast']),1)
        block=[r['block'] for r in full['new_ledger'] if r['cycle']['mint']][-1]
        short=[dict(row) for row in rows if row['blk']<=block]
        for r in short:
            if r['blk']==block:
                r.update(eff_gas_price_wei=10**12,pool_dUSDC=1,mizan_vol_usd=1,p60_v3_1bp=1)
        self.assertEqual(full['recast'],evaluate(short,10)['recast'])

    def test_withdrawal_and_floor(self):
        r=evaluate(won(),10)
        ledger=r['new_ledger']
        last=max(i for i,t in enumerate(ledger) if t['cycle']['mint'])
        self.assertEqual(ledger[last]['cycle']['audit']['rule'],'reopen')
        for i,t in enumerate(ledger):
            c,a=t['cycle'],t['anchors']
            if c['fee'] is not None:
                f=floor_fee(c['start_sqrt'],c['fill'][0]>0,a['oracle'],a['median'])
                self.assertTrue(f<=c['fee']<=MAX_FEE)
            self.assertEqual(bool(c.get('closed')),i>last)
            if i>last:
                self.assertEqual(c['wallet'],ledger[last]['cycle']['wallet'])
                self.assertEqual(c['fill'],(0,0))
