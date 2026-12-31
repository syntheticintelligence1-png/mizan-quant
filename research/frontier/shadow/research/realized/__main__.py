"""Compare cycle credit, the private two-wall model and both branch baselines."""
import argparse
import json

from ..continuation.frontier import USD, WEI
from ..native_grid.comparison import budget
from ..native_grid.replay import SCALE, dataset, ratio, simulate, won
from .replay import run
from .headroom import path_limit


def comparison(new, prior):
    # Difference at any terminal reference T (USDC micros per ETH) is
    # (dETH * T + dCash * WEI) / SCALE, independent of the final mark used.
    bound = budget(new, prior)
    de, dc = (new["ending"][key] - prior["ending"][key] for key in ("eth", "cash"))
    return {
        "strict_gross_win": bound is not None and bound > 0,
        "strict_net_win": None,
        "cost_limit_usd_if_prior_cost_zero": None if bound is None else
            ratio(bound.numerator, bound.denominator * SCALE, 12),
        "relative_wei": de, "relative_micro": dc,
        "terminal_break_even_usd": ratio(-dc * WEI, de * USD),
    }


def evaluate(rows, steps, proxy, full):
    prior = simulate(rows, steps, proxy=proxy)
    result = run(rows, steps, proxy=proxy)
    if prior["initial"] != result["initial"]:
        raise ArithmeticError("initial wallets differ")
    for a, b in zip(prior["ledger"], result["ledger"], strict=True):
        for key in ("block", "tx", "input_raw", "p60_micro", "reference_micro", "lagged_wei", "taker_wei"):
            if a[key] != b[key]:
                raise ArithmeticError(f"mismatched input {key}")
    stats = result["metrics"]
    stats.update(prior["metrics"])
    result["comparisons"] = {k: comparison(stats["cycle"], v)
                             for k, v in stats.items() if k != "cycle"}
    if not proxy:
        result["activation_budget"] = {k: path_limit(rows, result, k) for k in ("cycle", "opening_only")}
    if full:
        result["reference_ledger"] = prior["ledger"]
    else:
        del result["ledger"]
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--steps", choices=(10, 20, 50), type=int, default=10)
    parser.add_argument("--full", action="store_true")
    parser.add_argument("--proxy", action="store_true")
    parser.add_argument("--tape", choices=("won", "unwon", "joined"))
    args = parser.parse_args()
    w, u = won(), dataset()
    report = {k: evaluate(rows, args.steps, args.proxy, args.full)
              for k, rows in (("won", w), ("unwon", u), ("joined", w + u))
              if args.tape in (k, None)}
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
