"""Reconcile changes at execution, at the 60s label and at the final mark."""
from ..continuation.frontier import Flow
from ..native_grid.replay import SCALE, difference, ratio


def attribute(result):
    before, after = result["old_ledger"], result["new_ledger"]
    terminal = after[-1]["reference_micro"]
    spot = short = carry = dust = 0
    for old, new in zip(before, after, strict=True):
        if any(old[k] != new[k] for k in ("tx", "p60_micro", "reference_micro")):
            raise ValueError("misaligned trade")
        a, b = old["cycle"], new["cycle"]
        change = difference(Flow(*b["delta"]), Flow(*a["delta"]))
        roll = difference(Flow(*b["roll"]), Flow(*a["roll"]))
        price = new["reference_micro"]
        spot += change.gain(price)
        short += change.eth * (new["p60_micro"] - price)
        carry += change.eth * (terminal - price)
        dust += roll.gain(terminal)
    x, y = (result[k]["exact"] for k in ("before", "after"))
    if (spot + short != y["markout"] - x["markout"] or
            spot + carry + dust != y["end"] - x["end"]):
        raise ArithmeticError("attribution does not reconcile")
    values = dict(execution=spot, move_60s=short, move_terminal=carry, roll_terminal=dust)
    return dict(denominator=SCALE, numerators=values, terminal_micro=terminal,
                usd={k: ratio(v, SCALE, 12) for k, v in values.items()})
