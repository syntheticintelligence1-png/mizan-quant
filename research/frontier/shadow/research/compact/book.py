"""Choose a funded one-cell or two-cell book from pretrade venue prices."""
from ..activation.offer import cost
from ..continuation.amm import Pool, PIP, Q96
from ..continuation.frontier import WEI
from ..lot.quote import Lot, thresholds
from ..native_grid.centered import Offset, offset
from ..native_grid.geometry import _eth, _usdc
from ..native_grid.inverse import floor_fee, MAX_FEE, up
from ..native_grid.schedule import whole_path_ceiling


def dominated_at_seam(book, anchors, market):
    """Compare continuous marginal output per input at the spare wall entrance.

    Use rational prices throughout. A rival's first infinitesimal unit need
    not be available after other legs, so this is a placement signal only.
    """
    root = book.pool.sqrt
    seam = book.pool.ticks[1][0]
    if root == seam:
        return False
    down = root > seam
    keep = PIP - floor_fee(root, down, anchors.oracle, anchors.median)
    scale = Q96**2
    num, den = (seam**2, scale) if down else (scale, seam**2)
    for _, pool, fee, eth_first in market.rivals:
        if not pool.liquidity:
            continue
        rn, rd = ((pool.sqrt**2, scale) if down == eth_first
                  else (scale, pool.sqrt**2))
        if (PIP - fee) * rn * den >= keep * num * rd:
            return True
    return False


def min_depth(liquidity, root, cash):
    """Smallest L' allowing at most one ppm additional normalized price impact.

    For notional cash, its ratio to virtual USDC is cash*Q96/(L*root).
    Constrain the increase of that ratio. This does not bound future trades.
    """
    if any(type(v) is not int or v <= 0 for v in (liquidity, root, cash)):
        raise ValueError("positive liquidity, root and USDC budget required")
    z = cash * PIP * Q96
    return up(liquidity * z, z + liquidity * root)


def compact(anchors, market, wallet, history, state):
    root = anchors.target_sqrt
    base = offset(root, *wallet)
    if not dominated_at_seam(base, anchors, market):
        return base
    lo, seam, hi = (p for p, _ in base.pool.ticks)
    L = base.pool.liquidity
    if root > seam:
        # When removing a USDC-only wall, also release the minimum depth
        # adjustment in both tokens under a one-pip impact budget.
        cash = _usdc(seam, root, L, True)
        eth = _eth(root, hi, L, True)
        notional = min(cash, eth * market.mark // WEI)
        if notional:
            L = min_depth(L, root, notional)
        bid, ask, low, high = 0, L, seam, hi
    else:
        # If the surplus was ETH, preserve all USDC-side market depth.
        bid, ask, low, high = L, 0, lo, seam
    mint = _eth(root, high, L, True), _usdc(low, root, L, True)
    idle = tuple(a-b for a, b in zip(wallet, mint, strict=True))
    if min(idle) < 0:
        raise ArithmeticError("mint exceeds wallet")
    # A zero-liquidity entry pads the two-wall accounting interface.
    # Only the positive range is submitted in the model.
    pool = Pool(root, L, ((lo, bid), (seam, ask-bid), (hi, -ask)))
    return Offset(pool, idle, mint, bid, ask, base.tick)


def renew(anchors, market, wallet, history, state, previous):
    """Avoid an optional roll to a thinner book than the prior peak order."""
    proposal = compact(anchors, market, wallet, history, state)
    if state.pending or (proposal.bid and proposal.ask) or not previous.pool.liquidity:
        return True
    smaller = min(proposal.mint[0]*market.mark // WEI, proposal.mint[1])
    return smaller >= max(v.micros for v in history)


class Compact(Lot):
    """Charge for retained capital only on unanimous, covered inventory repairs."""
    __slots__ = ()

    def solve(self, down, x):
        trace = super().solve(down, x)
        b = self.position.book
        if trace["rule"] != "unanimous" or not (b.bid and b.ask):
            return trace
        market = self.original.market
        prices = thresholds(self.original, self.bid if down else self.ask, down, x)
        charge = cost(market.gas_wei, 115_000, market.mark, down)
        out = trace["final_output"]
        if not prices or out <= prices[-1] + charge:
            return trace
        target = out - charge
        fee = min(MAX_FEE, whole_path_ceiling(self.position, x, target, down))
        if fee <= trace["new_fee"]:
            return trace
        paid = self.position.pool.swap(x, fee, down)[0]
        if not prices[-1] < target <= paid <= out:
            raise ArithmeticError("recovery exceeded allowance")
        trace.pop("pip_step", None)
        trace.update(rule="retained", lot_fee=trace["new_fee"], lot_out=out,
                     bound=prices[-1], allowance=charge, final_output=paid,
                     new_fee=fee, goal=target, error=paid-target)
        return trace
