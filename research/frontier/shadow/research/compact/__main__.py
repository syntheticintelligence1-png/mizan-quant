"""Replay the frozen lot policy and the compact geometry on identical inputs."""
import argparse
import json

from ..activation.certificate import certify
from ..lot.quote import Lot, rival_clock
from ..native_grid.replay import dataset, won
from ..realized.__main__ import comparison
from ..realized.headroom import path_limit
from ..realized.replay import run
from .book import Compact, compact, renew
from .capital import measure, observe


def evaluate(rows, steps=10, proxy=False, extra=0):
    common = dict(rows=rows, steps=steps, proxy=proxy, arms=("cycle",),
                  clock=rival_clock, observe=observe)
    base = run(**common, wrap=Lot.post)
    new = run(**common, wrap=Compact.post, factory=compact, gate=renew, extra_units=extra)
    if base["initial"] != new["initial"]:
        raise ArithmeticError("initial balances")
    for a, b in zip(base["ledger"], new["ledger"], strict=True):
        if any(a[k] != b[k] for k in ("tx", "block", "input_raw", "lagged_wei",
                                      "reference_micro", "p60_micro", "anchors", "taker_wei")):
            raise ArithmeticError("different inputs")
    old, current = (r["metrics"]["cycle"] for r in (base, new))
    result = dict(before=old, after=current, comparison=comparison(current, old),
                  before_capital=measure(base), after_capital=measure(new),
                  arm="cycle", initial=new["initial"], decisions=new["decisions"],
                  proxy=proxy, steps=steps, extra_units=extra, old_ledger=base["ledger"],
                  new_ledger=new["ledger"])
    result["certificate"] = certify(result, rows)
    if not proxy and not extra:
        result.update(before_gas=path_limit(rows, base), after_gas=path_limit(rows, new))
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--steps", type=int, choices=(10, 20, 50), default=10)
    parser.add_argument("--extra", type=int, default=0)
    parser.add_argument("--proxy", action="store_true")
    parser.add_argument("--full", action="store_true")
    args = parser.parse_args()
    a, b = won(), dataset()
    table = {}
    for key, rows in (("won", a), ("unwon", b), ("joined", a+b)):
        r = evaluate(rows, args.steps, args.proxy, args.extra)
        if not args.full:
            del r["old_ledger"], r["new_ledger"]
        table[key] = r
    print(json.dumps(table, indent=2))


if __name__ == "__main__":
    main()
