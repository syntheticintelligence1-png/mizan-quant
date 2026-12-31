"""Sharp constant extra activation gas preserving the entire chosen path."""

from ..continuation.frontier import WEI, ZERO
from ..continuation.replay import Market
from ..native_grid.replay import raw_input, sample


def path_limit(rows, result, arm="cycle"):
    """Replay selected cuts versus the best route without MIZAN, including walkaway.

    Only actual router costs change. Keep keeper parameters and previously
    posted schedules fixed. All positive MIZAN cuts share the same activation
    charge, so they cannot overtake one another when it increases.
    """
    if result["proxy"]:
        raise ValueError("only the observed ETH/USDC rival set is supported")
    source = {r["tx"]: r for r in rows}
    limits = []
    for entry in result["ledger"]:
        f = entry[arm]["fill"]
        if tuple(f) == ZERO:
            continue
        row = source[entry["tx"]]
        order = sample(row)
        m = Market.prior(row, order.gas_wei, result["grid_steps"])
        book = m.raw_book(order.buy, raw_input(row, m, order))
        x, out = max(f), -min(f)
        cut = next(z for z in book.routes if z.x == x)
        outside = max(0, book.routes[0].net or 0)
        allowance = out + cut.net - outside - 1
        price, unit = (m.mark, WEI) if order.buy else (1, 1)
        max_units = allowance * unit // (order.gas_wei * price)
        if max_units < 115_000:
            raise ArithmeticError("reported fill is not competitive")
        limits.append(dict(block=row["blk"], extra_units=max_units - 115_000,
                           win_margin_raw=allowance + 1 - book.cost,
                           gas_wei=order.gas_wei, numerator_per_unit=order.gas_wei * price,
                           output_denominator=unit, gross_allowance_raw=allowance))
    return {"max_extra_units_same_path": min((x["extra_units"] for x in limits), default=None),
            "fills": limits}
