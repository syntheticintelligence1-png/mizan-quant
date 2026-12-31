"""Replay the bargaining and certified rival policies on identical inputs."""
from functools import partial
import argparse
import json

from ..activation.certificate import certify
from ..lot.quote import rival_clock
from ..bargain.policy import BargainEngine
from .policy import CoalitionEngine
from ..bargain.stress import stress
from ..envelope.account import attribute
from ..reserve.audit import replay_capital
from ..native_grid.replay import dataset, won
from ..realized.__main__ import comparison
from ..realized.headroom import path_limit
from ..realized.replay import run
from ..compact.capital import measure, observe


def evaluate(rows, steps=10, proxy=False, extra=0, guarded=True):
    common = dict(rows=rows, steps=steps, proxy=proxy, arms=("cycle",),
                  clock=rival_clock, observe=partial(observe, restore=False))
    prior = BargainEngine()
    base = run(**common, wrap=prior.post, factory=prior.mint, gate=prior.gate,
               advance=prior.advance)
    engine = CoalitionEngine(guarded)
    new = run(**common, wrap=engine.post, factory=engine.mint, gate=engine.gate,
              advance=engine.advance, extra_units=extra)
    funding = replay_capital(new, engine.reserve)
    if base["initial"] != new["initial"]:
        raise ArithmeticError("initial balances")
    for a, b in zip(base["ledger"], new["ledger"], strict=True):
        if any(a[k] != b[k] for k in ("tx", "block", "input_raw", "lagged_wei",
                                      "reference_micro", "p60_micro", "anchors", "taker_wei")):
            raise ArithmeticError("different inputs")
    old, current = (r["metrics"]["cycle"] for r in (base, new))
    result = dict(guarded=guarded, funding=funding, before=old, after=current, comparison=comparison(current, old),
                  before_capital=measure(base), after_capital=measure(new),
                  arm="cycle", initial=new["initial"], decisions=new["decisions"],
                  proxy=proxy, steps=steps, extra_units=extra, old_ledger=base["ledger"],
                  new_ledger=new["ledger"])
    result["certificate"] = certify(result, rows)
    result["attribution"] = attribute(result)
    result["stress"] = stress(result)
    if not proxy and not extra:
        result.update(before_gas=path_limit(rows, base), after_gas=path_limit(rows, new))
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--steps", type=int, choices=(4, 8, 10, 16, 20, 32, 50, 64), default=10)
    parser.add_argument("--extra", type=int, default=0)
    parser.add_argument("--proxy", action="store_true")
    parser.add_argument("--full", action="store_true")
    parser.add_argument("--constant-depth", action="store_true")
    args = parser.parse_args()
    a, b = won(), dataset()
    table = {}
    for key, rows in (("won", a), ("unwon", b), ("joined", a+b)):
        r = evaluate(rows, args.steps, args.proxy, args.extra, not args.constant_depth)
        if not args.full:
            del r["old_ledger"], r["new_ledger"], r["funding"]["history"]
        table[key] = r
    print(json.dumps(table, indent=2))


if __name__ == "__main__":
    main()
