"""Compare each candidate against the exact closed-cycle replay on identical rows."""
import argparse
import json

from ..native_grid.replay import won, dataset
from ..realized.replay import run
from ..realized.__main__ import comparison
from ..realized.headroom import path_limit
from .offer import Tariff
from .certificate import certify


def evaluate(rows, n=10, proxy=False, arm="cycle", extra_units=0):
    args = dict(rows=rows, steps=n, proxy=proxy, arms=(arm,))
    old = run(**args)
    new = run(**args, wrap=Tariff.post, extra_units=extra_units)
    if old["initial"] != new["initial"]:
        raise ArithmeticError("starting portfolios differ")
    for a, b in zip(old["ledger"], new["ledger"], strict=True):
        for k in ("block", "tx", "input_raw", "reference_micro", "lagged_wei",
                  "taker_wei", "side", "p60_micro"):
            if a[k] != b[k]:
                raise ArithmeticError(k)
    before, after = old["metrics"][arm], new["metrics"][arm]
    result = dict(before=before, after=after, comparison=comparison(after, before),
                  extra_units=extra_units, proxy=proxy, arm=arm, steps=n,
                  initial=old["initial"], decisions=old["decisions"])
    if not proxy and not extra_units:
        result.update(before_gas=path_limit(rows, old, arm), after_gas=path_limit(rows, new, arm))
    result.update(old_ledger=old["ledger"], new_ledger=new["ledger"])
    result["certificate"] = certify(result, rows)
    return result


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--steps", type=int, choices=(10, 20, 50), default=10)
    p.add_argument("--arm", choices=("cycle", "blind", "all_updates"), default="cycle")
    p.add_argument("--full", action="store_true")
    p.add_argument("--extra-units", type=int, default=0)
    p.add_argument("--proxy", action="store_true")
    args = p.parse_args()
    a, b = won(), dataset()
    table = {}
    for name, tape in (("won", a), ("unwon", b), ("joined", a + b)):
        r = evaluate(tape, args.steps, args.proxy, args.arm, args.extra_units)
        if not args.full:
            del r["old_ledger"], r["new_ledger"]
        table[name] = r
    print(json.dumps(table, indent=2))


if __name__ == "__main__":
    main()
