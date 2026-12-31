"""Reconcile exposure, gas timing and matched exits. Run from archive root."""
from copy import deepcopy
from pathlib import Path
import json
from audit18 import read, D, check_floors, calculate, lines
from bench import score


def timed(path, arm, when):
    # Price-only control. Never move redemption through a subsequent trade.
    tape = deepcopy(path)
    ledger = tape["new_ledger"]
    for row in ledger:
        c = row["cycle"]
        c.pop("closed", None)
        if row["block"] >= when:
            assert c["fee"] is None and not c["mint"]
            c["closed"] = True
    exit_row = next(r for r in ledger if r["block"] == when)
    new = deepcopy(arm)
    new["calls"][-1] = [exit_row[k] for k in ("block","taker_wei","reference_micro")]
    new["report"] = score(dict(summary=tape["after"],calls=new["calls"]),arm["report"]["detail"])
    return calculate(tape,new,creation)


creation = read("stream-costs.json")["creation"][1]
