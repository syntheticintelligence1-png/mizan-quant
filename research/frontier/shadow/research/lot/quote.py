"""A size-independent output charge inferred from a shadow unwind of the lot."""
from bisect import bisect_right

from ..activation.offer import Tariff
from ..continuation.amm import NoLiquidity
from ..native_grid.geometry import MAX_DELTA
from ..native_grid.inverse import MAX_FEE, price_x8, up
from ..native_grid.schedule import whole_path_ceiling
from ..realized.cycle import risk_cost
from ..realized.replay import should_mint


def rival_clock(arm, position, state, anchors, _depth_changed):
    """While flat, move only on unanimous displacement. Ignore MIZAN depth."""
    if position is None:
        return True
    if state.eth:
        # A stale book with no trade since the last roll cannot release proceeds.
        return bool(any(position.growth) or state.pending) and should_mint(
            "blind", position, state, anchors, False)
    return not anchors.low <= price_x8(position.pool.sqrt) <= anchors.high


def thresholds(offer, reserve, down, amount):
    best = 0
    for _, pool, fee, eth_first in offer.market.rivals:
        try:
            best = max(best, pool.swap(amount, fee, down == eth_first)[0])
        except NoLiquidity:
            continue
    return reserve.targets(best) if best else []


def slack(targets, output):
    """Largest integer output reduction retaining every cleared sample at this size."""
    k = bisect_right(targets, output)
    return (k, output - targets[k-1]) if k >= 2 else (k, 0)


class Lot(Tariff):
    __slots__ = ()

    def reference(self, down, reserve):
        c = self.original.cycle
        # ETH short -> restore the ETH sold from the original wallet.
        # ETH long -> ask for the unrecovered cash cost. A probe never settles.
        size = abs(c.eth if down else c.basis)
        if c.eth * c.basis >= 0 or not 0 < size <= MAX_DELTA:
            return None
        ref = super().solve(down, size)
        if ref["reason"] not in ("ordinary_repair", "tariff"):
            return None
        gross = self.position.pool.swap(size, ref["new_fee"], down)[0]
        targets = thresholds(self.original, reserve, down, size)
        count, toll = slack(targets, gross)
        if not toll:
            return None
        return dict(reference_input=size, reference_output=gross, reference_count=count,
                    reference_bound=targets[count-1], toll_raw=toll)

    def solve(self, down, x):
        old = super().solve(down, x)
        fee = old["new_fee"]
        audit = dict(old, activation_fee=fee, rule="unchanged")
        if fee == MAX_FEE or old["reason"] in ("empty", "over_capacity"):
            return audit
        q = self.original
        out = self.position.pool.swap(x, fee, down)[0]
        reserve = self.bid if down else self.ask
        targets = thresholds(q, reserve, down, x)
        k = bisect_right(targets, out)
        if k < 2:
            return audit
        z = q.cycle.eth
        if z and (z > 0) != down and (x if down else out) <= abs(z):
            ref = self.reference(down, reserve)
            if not ref:
                return audit
            goal = out - ref["toll_raw"]
            rule = "lot"
            if len(targets) in (k, ref["reference_count"]):
                # A unanimous standalone win has an outside option at every
                # sampled price. Retain that option or skip the surcharge.
                goal = max(goal, targets[-1], out - reserve.toll)
                rule = "unanimous"
            audit.update(ref)
        elif (old["debit"] or not z) and k < len(targets):
            # The integer minimax center of the last two cleared thresholds.
            goal = up(targets[k-1] + targets[k-2], 2)
            rule = "center"
        else:
            return audit
        if goal <= 0 or goal >= out:
            return audit
        new = min(MAX_FEE, whole_path_ceiling(self.position, x, goal, down))
        if new < fee:
            raise ArithmeticError("activation quote already reaches the goal")
        if new == fee:
            return audit
        paid = self.position.pool.swap(x, new, down)[0]
        if not goal <= paid <= out:
            raise ArithmeticError("invalid price translation")
        debit = old["debit"]
        if debit:
            delta = q.change(down, x, new)
            charge = risk_cost(delta, q.anchors)
            if delta.eth * z <= 0 or charge > debit:
                return audit
            debit = charge
        # Bound the translation error with the actual adjacent pip.
        if new < MAX_FEE:
            below = self.position.pool.swap(x, new+1, down)[0]
            if below >= goal:
                raise ArithmeticError("non-maximal fee")
            audit["pip_step"] = paid - below
        audit.update(rule=rule, new_fee=new, debit=debit, activation_out=out,
                     final_output=paid, goal=goal, error=paid-goal,
                     cleared_before=k, cleared_after=bisect_right(targets, paid))
        return audit
