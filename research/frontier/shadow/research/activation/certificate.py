"""Integer checks on matched route inputs and raw withdrawable balances."""
from ..continuation.frontier import Flow, ZERO
from ..native_grid.replay import difference


def certify(result, rows):
    """Independently reconcile ledger totals, including each rounding loss."""
    arm = result["arm"]
    src = {r["tx"]: r for r in rows}
    start = Flow(**result["initial"])
    checks = []
    receipts = []
    for side, ledger in (("before", result["old_ledger"]), ("after", result["new_ledger"])):
        wallet, total, volume, fills, activations = start, 0, 0, 0, 0
        path = []
        last = -1
        for entry in ledger:
            trade = entry[arm]
            if entry["block"] <= last or src[entry["tx"]]["blk"] != entry["block"]:
                raise ArithmeticError("invalid block order or transaction")
            last = entry["block"]
            fill = Flow(*trade["fill"])
            delta = Flow(*trade["delta"])
            roll = Flow(*trade["roll"])
            if max(roll) > 0 or (not trade["mint"] and roll != ZERO):
                raise ArithmeticError("invalid remint")
            if fill == ZERO:
                if delta != ZERO or trade["fee"] is not None or trade["charge"]:
                    raise ArithmeticError("unfilled trade changed funded state")
            else:
                fills += 1
                volume += abs(fill.cash)
                if max(fill) + sum(x[1] for x in trade["legs"]) != entry["input_raw"]:
                    raise ArithmeticError("parent imbalance")
                if not 50 <= trade["fee"] <= 50_000:
                    raise ArithmeticError("invalid scalar fee")
                units = 115_000 + (result["extra_units"] if side == "after" else 0)
                activations += units * entry["taker_wei"] * entry["reference_micro"]
                original = src[entry["tx"]]
                if side == "after" and "tx_gas_used" in original:
                    receipts.append(dict(tx=entry["tx"], block=last,
                                         original_tx_gas=original["tx_gas_used"],
                                         original_tx_cost_wei=original["tx_gas_used"] *
                                         original["eff_gas_price_wei"]))
            total += delta.gain(entry["p60_micro"])
            wallet = wallet.after(roll).after(delta)
            if wallet != tuple(trade["wallet"]) or not wallet.funds(ZERO):
                raise ArithmeticError("wallet reconciliation")
            path.append((entry["tx"], entry["side"], max(fill), wallet))
        mark = ledger[-1]["reference_micro"]
        exact = result[side]["exact"]
        if (len(path) != result["decisions"] or not path or fills != result[side]["fills"]
                or volume != exact["volume_micro"] or total != exact["markout"]
                or activations != exact["taker_activation"]
                or wallet.gain(mark) - start.gain(mark) != exact["end"]):
            raise ArithmeticError("inconsistent summary")
        checks.append(path)

    minimum = None
    changes = violations = strict = 0
    for a, b in zip(*checks, strict=True):
        if a[:2] != b[:2]:
            raise ArithmeticError("different markets")
        changes += a[2] != b[2]
        diff = difference(b[3], a[3])
        violations += int(min(diff) < 0)
        strict += int(min(diff) >= 0 and max(diff) > 0)
        minimum = diff if minimum is None else Flow(*map(min, minimum, diff))
    return dict(decisions=len(checks[0]), different_allocations=changes,
                raw_balance_violations=violations, strict_prefixes=strict,
                minimum_delta=minimum._asdict(), terminal_delta=diff._asdict(),
                matched_path_dominance=(changes == violations == 0 and max(diff) > 0),
                original_won_receipts=receipts)
