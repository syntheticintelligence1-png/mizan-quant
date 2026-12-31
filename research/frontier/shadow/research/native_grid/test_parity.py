import unittest

from scripts.v4_inverse_shadow_replay import (
    swap_exact_in_eth_usdc_v4, swap_exact_in_usdc_weth_v3,
)
from ..continuation.frontier import USD
from ..continuation.replay import Market, dataset, scalar
from .replay import won


class TestSnapshotParity(unittest.TestCase):
    def test_single_band_on_all_source_snapshots(self):
        checks = 0
        for row in won() + dataset():
            m = Market.prior(row, 1, 10)
            value = scalar(row.get("mizan_vol_usd", row.get("parent_vol_usd")), USD)
            for down in (False, True):
                x = m.amount(down, value)
                for _, pool, f, eth_first in m.rivals + (("mizan", m.pool, 50, True),):
                    reference = swap_exact_in_eth_usdc_v4 if eth_first else swap_exact_in_usdc_weth_v3
                    root, out = reference(pool.sqrt, pool.liquidity, x, f, down)
                    got, after = pool.swap(x, f, down == eth_first)
                    self.assertEqual((got, after.sqrt), (out, root))
                    checks += 1
        self.assertEqual(checks, 656)
