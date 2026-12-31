import unittest
from types import SimpleNamespace
from .queue import OPEN, ROLL, activation, replay, sample, WARMUP
from ..native_grid.replay import dataset, won


class AuctionTests(unittest.TestCase):
    def test_strict(self):
        m = SimpleNamespace(gas_wei=1, mark=1)
        self.assertEqual(activation(False, [OPEN], m), (False, False))
        self.assertEqual(activation(False, [OPEN+1], m), (True, False))
        self.assertEqual(activation(True, [0], m), (True, False))
        self.assertEqual(activation(True, [-1], m), (True, False))
        self.assertEqual(activation(True, [], m), (False, True))

    def test_future(self):
        for tape in (won(), dataset()):
            a = replay(tape)
            b = replay([dict(r, p60_v3_1bp=1) for r in reversed(tape)])
            self.assertEqual([r['cycle'] for r in a['new_ledger']], [r['cycle'] for r in b['new_ledger']])
            self.assertNotEqual(a['after']['exact']['markout'], b['after']['exact']['markout'])
            for row in a['new_ledger']:
                if not row['cycle']['mint']:
                    continue
                short = [dict(r) for r in tape if r['blk'] <= row['block']]
                for r in short:
                    if r['tx'] == row['tx']:
                        r.update(eff_gas_price_wei=10**12, eff_gas_price_gwei=1000, parent_vol_usd=10,
                                 mizan_vol_usd=10, pool_dETH='0.005', pool_dUSDC=10)
                end = replay(short)['new_ledger'][-1]
                self.assertEqual(end['signal'], row['signal'])
                for field in ('mint','start_sqrt','lower_L','upper_L','before','roll'):
                    self.assertEqual(end['cycle'][field], row['cycle'][field])

    def test_money(self):
        for rows in (won(), dataset(), won()+dataset()):
            result = replay(rows)
            wallet = list(result['initial'].values())
            for r in result['new_ledger']:
                t = r['cycle']
                if t['mint'] and t['before']['released']:
                    self.assertGreater(t['before']['released']*10**18, ROLL*r['lagged_wei']*r['reference_micro'])
                wallet = [v+x+y for v,x,y in zip(wallet,t['roll'],t['delta'],strict=True)]
                self.assertEqual(list(t['wallet']), wallet)
                self.assertGreaterEqual(min(wallet), 0)

    def test_missing(self):
        with self.assertRaises(ValueError):
            replay(dataset()[:WARMUP])
