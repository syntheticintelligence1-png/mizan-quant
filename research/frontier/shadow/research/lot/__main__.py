"""Compare against the previous activation policy, optionally on alternate clocks."""
import argparse
import json

from ..activation.certificate import certify
from ..activation.offer import Tariff
from ..native_grid.replay import dataset, won
from ..realized.__main__ import comparison
from ..realized.headroom import path_limit
from ..realized.replay import run, should_mint
from .quote import Lot, rival_clock
from .rank import ranking


def evaluate(rows, steps=10, mode="primary", extra=0):
    if mode not in ("primary", "clock", "blind", "proxy"):
        raise ValueError("unknown scenario")
    arm = "blind" if mode == "blind" else "cycle"
    proxy = mode == "proxy"
    common = dict(rows=rows, steps=steps, proxy=proxy, arms=(arm,))
    base = run(**common, wrap=Tariff.post,
               clock=rival_clock if mode == "clock" else should_mint)
    new = run(**common, wrap=Lot.post, extra_units=extra, clock=rival_clock, audit_route=ranking)
    if base["initial"] != new["initial"]:
        raise ArithmeticError("initial wallet mismatch")
    for u, v in zip(base["ledger"], new["ledger"], strict=True):
        if any(u[key] != v[key] for key in ("tx", "block", "input_raw", "reference_micro",
                                            "p60_micro", "taker_wei", "lagged_wei", "anchors")):
            raise ArithmeticError("different information set")
    a, b = base["metrics"][arm], new["metrics"][arm]
    r = dict(before=a, after=b, comparison=comparison(b, a), extra_units=extra,
             proxy=proxy, arm=arm, steps=steps, mode=mode, initial=new["initial"],
             decisions=new["decisions"], old_ledger=base["ledger"], new_ledger=new["ledger"])
    r["certificate"] = certify(r, rows)
    if not extra and not proxy:
        r.update(before_gas=path_limit(rows, base, arm), after_gas=path_limit(rows, new, arm))
    return r


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--steps", type=int, choices=(10, 20, 50), default=10)
    p.add_argument("--mode", choices=("primary", "clock", "blind", "proxy"), default="primary")
    p.add_argument("--extra", type=int, default=0)
    p.add_argument("--full", action="store_true")
    args = p.parse_args()
    a, b = won(), dataset()
    result = {}
    for key, rows in (("won", a), ("unwon", b), ("joined", a+b)):
        report = evaluate(rows, args.steps, args.mode, args.extra)
        if not args.full:
            del report["old_ledger"], report["new_ledger"]
        result[key] = report
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
