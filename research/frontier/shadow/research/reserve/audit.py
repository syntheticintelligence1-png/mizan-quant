"""Replay only the funded ranges after taking the reserve out at inception."""
from ..continuation.amm import Pool
from ..continuation.frontier import Flow, ZERO
from ..native_grid.centered import Offset, align
from ..native_grid.geometry import _eth, _usdc
from ..native_grid.portfolio import Position
from ..native_grid.replay import difference, ratio, SCALE


def replay_capital(report, reserve):
    account = difference(Flow(**report["initial"]), reserve)
    if not account.funds(ZERO) or not reserve.funds(ZERO):
        raise ArithmeticError("invalid opening partition")
    first = report["ledger"][0]["reference_micro"]
    pos, custody = None, account
    history = []
    for row in report["ledger"]:
        trade = row["cycle"]
        info = trade["capital"]
        if trade["mint"]:
            lo, mid, hi = info["boundaries"]
            bid, ask = trade["lower_L"], trade["upper_L"]
            root = trade["start_sqrt"]
            if not lo <= root <= hi or root != info["initial_root"]:
                raise ArithmeticError("wrong placement")
            lower, upper = min(root, mid), max(root, mid)
            need = Flow(_eth(lower, mid, bid, True)+_eth(upper, hi, ask, True),
                        _usdc(lo, lower, bid, True)+_usdc(mid, upper, ask, True))
            if not account.funds(need) or tuple(need) != tuple(info["mint"]):
                raise ArithmeticError("mint would consume isolated reserve")
            spare = difference(account, need)
            pool = Pool(root, bid if root < mid else ask,
                        ((lo, bid), (mid, ask-bid), (hi, -ask)))
            book = Offset(pool, spare, need, bid, ask, align(mid))
            pos = Position(book, pool)
            custody = account
        if pos is None or pos.pool.sqrt != trade["start_sqrt"]:
            raise ArithmeticError("unreconciled initial state")
        if pos.withdrawable() != account.after(Flow(*trade["roll"])):
            raise ArithmeticError("incorrect roll")
        fill = Flow(*trade["fill"])
        if fill != ZERO:
            out, pos = pos.settle(max(fill), trade["fee"], fill.eth > 0)
            if out != -min(fill):
                raise ArithmeticError("unfunded quote")
            custody = custody.after(fill)
        account = pos.withdrawable()
        if (not custody.funds(account) or not account.funds(ZERO)
                or account.after(reserve) != tuple(trade["wallet"])
                or pos.pool.sqrt != trade["end_sqrt"]
                or pos.growth != tuple(trade["growth_x128"])):
            raise ArithmeticError("partition drift")
        history.append(dict(block=row["block"], funded=account, idle=pos.book.idle))
    return dict(reserve=reserve._asdict(), opening_usd=ratio(reserve.gain(first), SCALE),
                deployed_wallet_usd=ratio(difference(Flow(**report["initial"]), reserve).gain(first), SCALE),
                checks=len(history), history=history)
