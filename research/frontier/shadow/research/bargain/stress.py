"""Affine adversarial repricing of two frozen paths. No replay labels required."""
from ..continuation.frontier import WEI
from ..native_grid.replay import ratio, SCALE


def bound(cash, terms, denominator):
    # Each term is a signed ETH quantity times its own prior mark. For
    # independent relative displacements in [-r,r] choose each opposing sign.
    center = cash * WEI + sum(terms)
    slope = sum(abs(t) for t in terms)
    # Positive prices can be arbitrarily small or large.
    universal = cash >= 0 and all(t >= 0 for t in terms) and center > 0
    return dict(center=center, slope=slope, denominator=denominator,
                at_prior=ratio(center, denominator, 12),
                all_positive_marks=universal,
                strict_half_price_to_one_and_half=(2*center > slope))


def stress(result):
    old, new = result["before"], result["after"]
    va, vb = (v["exact"]["volume_micro"] for v in (old, new))
    if not va or not vb:
        return None
    eth, weighted = [], []
    cash = adjusted = 0
    for a, b in zip(result["old_ledger"], result["new_ledger"], strict=True):
        if a["tx"] != b["tx"] or a["reference_micro"] != b["reference_micro"]:
            raise ValueError("mismatched prices")
        p = a["reference_micro"]
        e0, u0 = a["cycle"]["delta"]
        e1, u1 = b["cycle"]["delta"]
        eth.append((e1-e0)*p)
        cash += u1-u0
        weighted.append((e1*va-e0*vb)*p*10000)
        adjusted += (u1*va-u0*vb)*10000
    du = new["ending"]["cash"] - old["ending"]["cash"]
    de = new["ending"]["eth"] - old["ending"]["eth"]
    return dict(markout_usd=bound(cash, eth, SCALE),
                markout_bp=bound(adjusted, weighted, WEI*va*vb),
                end_usd=bound(du, (de*p,), SCALE))
