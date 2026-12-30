"""Run with python -m research.continuation from the repository root."""
from argparse import ArgumentParser
import json

from .frontier import Flow, USD, WEI, witness
from .replay import dataset, replay


def main():
    cli = ArgumentParser(description=__doc__)
    cli.add_argument("--capital", type=int, default=5200, help="upper endpoint in dollars")
    cli.add_argument("--steps", type=int, default=10, help="router intervals")
    cli.add_argument("--lookback", type=int, default=8, help="distinct prior blocks sampled")
    cli.add_argument("--horizon", type=int, default=2, help="continuation horizon, at least two")
    cli.add_argument("--direct-margin", type=int,
                     help="compile direct-output policies with this improvement in micros")
    cli.add_argument("--realized-gas", action="store_true",
                     help="only the taker sees effective transaction gas after the post")
    cli.add_argument("--full", action="store_true", help="include ledger and capital bands")
    cli.add_argument("--witness", action="store_true", help="show the two-stage example only")
    args = cli.parse_args()
    if args.witness:
        p = witness()
        for label in p.fronts[0]:
            decision = p.choose(Flow(label.eth, label.cash))
            print(f"{label.eth // WEI} ETH + {label.cash // USD} USDC  "
                  f"{decision.name:10}  expected gain ${float(decision.total_usd):.2f}")
        return
    report = replay(dataset(), args.lookback, args.steps, args.capital, args.horizon,
                    args.realized_gas, args.direct_margin)
    if not args.full:
        del report["ledger"]
        report["band_count"] = len(report.pop("capital_bands"))
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
