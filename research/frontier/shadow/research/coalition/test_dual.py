from fractions import Fraction as F
import random
import unittest

from .dual import intercept, local, collectible
from .support import Edge
from .queue import replay
from .rent import transform
from ..native_grid.replay import won, dataset


class DualTests(unittest.TestCase):
    def test_exact_intercept(self):
        rng = random.Random(8453)
        for _ in range(1000):
            a, b, h = [F(rng.randrange(1, 2**128), rng.randrange(1, 2**64))
                       for _ in range(3)]
            h = h / (1 << 64)
            n = intercept(a, b, h)
            c = b*h
            if a <= c:
                self.assertEqual(n, 0)
                continue
            def ok(k):
                return a+c >= k and (a+c-k)**2 >= 4*a*c
            self.assertTrue(ok(n))
            self.assertFalse(ok(n+1))
        self.assertEqual(intercept(100, 4, 1), 64)
        with self.assertRaises(ValueError):
            intercept(1, 0, 1)

    def test_duality(self):
        e = Edge('case', F(10**29, 71), F(10**18, 3), None)
        for x in [1, 10**9, 10**18, 10**36]:
            n = local(e, x)
            self.assertEqual(n, intercept(e.a, e.b, e.rate(x)))
            self.assertLessEqual(collectible(e, int(e.bound(x))), n)

    def test_labels_and_prefix(self):
        for tape in (won(), dataset()):
            real = replay(tape, transform=transform)['new_ledger']
            blind = replay([dict(r,p60_v3_1bp=1) for r in reversed(tape)],
                           transform=transform)['new_ledger']
            self.assertEqual([r['cycle'] for r in real], [r['cycle'] for r in blind])
            changed = [r for r in real if r['cycle'].get('audit', {}).get('rule') == 'dual']
            self.assertTrue(changed)
            last = changed[0]
            prefix = replay([r for r in tape if r['blk'] <= last['block']], transform=transform)
            self.assertEqual(prefix['new_ledger'], real[:len(prefix['new_ledger'])])
            for r in changed:
                a = r['cycle']['audit']
                self.assertGreater(a['new_fee'], a['prior_fee'])
                self.assertLessEqual(a['new_fee'], 50000)
                self.assertEqual(a['retained'], a['prior_output'] - a['final_output'])
                self.assertTrue(0 < a['retained'] <= a['ticket'] <= a['budget']//2)
                self.assertEqual(a['debit'], 0)
