"""Generate exact-input comparisons and optional raw ledgers."""
import argparse
import json

from .replay import dataset, won, simulate
from .comparison import diagnostics


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--steps", type=int, choices=(10, 20, 50), default=10)
    ap.add_argument("--full", action="store_true")
    ap.add_argument("--proxy", action="store_true", help="separate 30 bp ETH/USDC sensitivity")
    args = ap.parse_args()
    u, w = dataset(), won()
    report = {}
    for kind, rows in (("won", w), ("unwon", u), ("joined", w + u)):
        result = simulate(rows, args.steps, proxy=args.proxy)
        result["comparisons"] = diagnostics(result)
        if not args.full:
            result.pop("ledger")
        report[kind] = result
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
