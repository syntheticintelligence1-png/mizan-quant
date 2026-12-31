"""Maximum maker cost consistent with three simultaneous strict improvements."""
from fractions import Fraction as F

from .replay import CANDIDATE, CONTROL, DIRECT, NATIVE, SCALE, ratio


def budget(new, old, baseline_cost=0):
    """All inputs in units of 1/SCALE dollars except micro-USDC volume.

    This is an open upper bound on total maker costs under a common USD
    charge to trade markout and terminal wealth. It never imputes gas.
    """
    if type(baseline_cost) is not int or baseline_cost < 0:
        raise ValueError("nonnegative baseline charge required")
    a, b = new["exact"], old["exact"]
    if a["denominator"] != SCALE or b["denominator"] != SCALE:
        raise ValueError("unit mismatch")
    if not min(a["volume_micro"], b["volume_micro"]) > 0:
        return None
    return min(F(a["markout"] - b["markout"] + baseline_cost),
               F(a["end"] - b["end"] + baseline_cost),
               F(a["markout"]) - F((b["markout"] - baseline_cost) * a["volume_micro"],
                                   b["volume_micro"]))


def diagnostics(result):
    stats = result["metrics"]
    comparisons = {}
    for k in (NATIVE, DIRECT, CONTROL):
        if k not in stats:
            continue
        limit = budget(stats[CANDIDATE], stats[k])
        comparisons[k] = {
            "strict_gross_win": limit is not None and limit > 0,
            "strict_maker_cost_ceiling_usd_if_reference_cost_zero":
                None if limit is None else ratio(limit.numerator, limit.denominator * SCALE, 12),
            "strict_net_win": None,
        }
    return comparisons
