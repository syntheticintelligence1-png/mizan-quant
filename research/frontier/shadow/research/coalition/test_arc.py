from unittest import TestCase
from .arc import area
from arc_run import evaluate, won, dataset


class TestArc(TestCase):
    def test_area(self):
        self.assertEqual(area(3,12),4)
        self.assertEqual(area(-1,12),0)
        self.assertEqual(area(3,-1),0)
        self.assertEqual(area(1<<66,1<<66),0)

    def test_causal(self):
        for rows in (won(),dataset()):
            report=evaluate(rows,10)
            other=evaluate([dict(t,p60_v3_1bp=1) for t in reversed(rows)],10)
            self.assertEqual(report['recast'],other['recast'])
            self.assertEqual([r['cycle'] for r in report['new_ledger']],
                             [r['cycle'] for r in other['new_ledger']])

    def test_no_current_order_in_depth(self):
        rows=won()
        r=evaluate(rows,10)
        opens=[v['block'] for v in r['new_ledger'] if v['cycle']['mint']]
        self.assertEqual(len(opens),2)
        pre=[dict(t) for t in rows if t['blk']<=opens[-1]]
        for t in pre:
            if t['blk']==opens[-1]:
                t.update(eff_gas_price_wei=10**12,eff_gas_price_gwei=1000,
                         mizan_vol_usd=1,pool_dUSDC=1,parent_vol_usd=1)
        self.assertEqual(r['recast'],evaluate(pre,10)['recast'])

    def test_repair_and_virtual(self):
        for rows,rule in ((won(),'virtual'),(dataset(),'depth')):
            r=evaluate(rows,10)
            matches=[v['cycle']['audit'] for v in r['new_ledger']
                     if v['cycle'].get('audit',{}).get('rule')==rule]
            self.assertTrue(matches)
            for hit in matches:
                self.assertGreater(hit['new_fee'],hit['prior']['new_fee'])
                self.assertEqual(hit['debit'],0)
                if rule=='virtual':
                    self.assertGreaterEqual(hit['paid'],hit['target'])
                    rec=r['recast'][0]
                    self.assertLess(rec['depth'],rec['cap'])
                    self.assertEqual(rec['y'],rec['paid'])
                else:
                    c=hit['certificate']
                    self.assertEqual(c['gap'],area(c['half'],c['full']))
