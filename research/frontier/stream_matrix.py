"""Causal reserve split and cold gas comparisons. Run from archive root."""
import json
import os
import shutil
import sys
from pathlib import Path

from fixtures import export
from bench import measure, score, D
sys.path.insert(0, str(Path("shadow").resolve()))


def budget(ledger, initial):
    """Compile a funding trace from pre-mint wallet and proposed book only."""
    wallet = list(initial)
    outside = None
    result = []
    for row in ledger:
        c = row["cycle"]
        if c["mint"]:
            idle = c["capital"]["idle"]
            mint = c["capital"]["mint"]
            assert all(a+b == w and min(a,b) >= 0 for a,b,w in zip(idle,mint,wallet,strict=True))
            if outside is None:
                outside = list(idle)
            # Idle is the balance remaining after the proposed burn + mint.
            # The manager owns the previous wallet minus the held-back amounts.
            due = [max(0, reserve-left) for reserve,left in zip(outside,idle,strict=True)]
            if due[1]:
                raise ValueError("requires separate token funding")
            outside[0] -= due[0]
            result.append(dict(block=row["block"], held=outside.copy(), topup=due[0],
                               price=row["reference_micro"], wallet=wallet.copy(), mint=mint))
        wallet=c["wallet"]
        if outside is not None:
            assert all(0<=x<=y for x,y in zip(outside,wallet,strict=True))
    if not 1<=len(result)<=2:
        raise ValueError("runner supports one opening and at most one roll")
    return result
