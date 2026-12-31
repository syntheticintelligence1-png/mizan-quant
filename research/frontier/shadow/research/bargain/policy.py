"""Scalar-only exact-input shadow policy. Probes have no state effects."""
from bisect import bisect_right
from math import prod

from ..continuation.amm import NoLiquidity
from ..envelope.policy import Envelope, EnvelopeEngine
from ..lot.quote import thresholds
from ..native_grid.geometry import MAX_DELTA
from ..native_grid.inverse import MIN_FEE, MAX_FEE
from ..native_grid.schedule import whole_path_ceiling


def score(retained, budgets):
    """Zero at walkaway, otherwise product in raw output units."""
    if retained <= 0 or retained >= min(budgets):
        return 0
    return retained * prod(b - retained for b in budgets)


def peak(budgets):
    """Leftmost raw maximizer by the decreasing consecutive-product ratio."""
    if not budgets or any(type(b) is not int or b <= 0 for b in budgets):
        raise ValueError("positive integer budgets required")
    lo, hi = 0, min(budgets) - 1
    while lo < hi:
        mid = (lo + hi) // 2
        if score(mid, budgets) < score(mid+1, budgets):
            lo = mid+1
        else:
            hi = mid
    return lo


def bargain(position, down, amount, fee, budgets):
    """Optimize on attainable outputs, allowing repeated and skipped amounts."""
    if type(fee) is not int or not MIN_FEE <= fee <= MAX_FEE:
        raise ValueError("invalid baseline fee")
    raw = peak(budgets)
    pool = position.pool
    old = pool.swap(amount, fee, down)[0]
    if not 0 < old <= MAX_DELTA or not raw or fee == MAX_FEE:
        return fee
    # Output must be positive. If the peak lies between two attainable
    # reductions, the winner is a neighbor of the gap, or the baseline.
    target = max(1, old-raw)
    boundary = min(MAX_FEE, whole_path_ceiling(position, amount, target, down))
    if boundary < fee:
        raise ArithmeticError("lost reachable baseline")
    best, winner = 0, fee
    for f in (boundary, boundary+1):
        if f > MAX_FEE:
            continue
        out = pool.swap(amount, f, down)[0]
        value = score(old-out, budgets) if out else 0
        if value > best:
            # Invert the next higher output to find the first fee on a plateau.
            first = max(fee, whole_path_ceiling(position, amount, out+1, down)+1)
            if first > f or pool.swap(amount, first, down)[0] != out:
                raise ArithmeticError("unreachable fee plateau")
            best, winner = value, first
    return winner


class Bargain(Envelope):
    __slots__ = ()

    def solve(self, down, x):
        base = super().solve(down, x)
        q = self.live.original
        c, pos = q.cycle, self.position
        fee = base["new_fee"]
        if not c.eth or base["debit"] or fee == MAX_FEE:
            return base
        reserve = self.live.bid if down else self.live.ask
        try:
            old = pos.pool.swap(x, fee, down)[0]
            if not 0 < old <= MAX_DELTA:
                return base
            strikes = thresholds(q, reserve, down, x)
            count = bisect_right(strikes, old)
            if not count:
                return base
            ref, posted, output = x, fee, old
            if pos.book.bid and pos.book.ask:
                # On two walls keep the cash input of an already priced ETH
                # sale fixed. Each activated outside leg caps the surplus.
                if down or base["rule"] != "dispersion" or count != len(strikes):
                    return base
                kind = "retained_eth"
                # For ETH output the strict rival threshold rises with gas,
                # including when the rival net is negative. Pair by gas rank.
                costs = sorted(cr for _, cr in reserve.costs)
                budgets = tuple(min(old-s+1, cr) for s, cr in zip(strikes, costs, strict=True))
            else:
                if (c.eth > 0) == down:
                    if base["rule"] != "extend":
                        return base
                    kind = "extension"
                else:
                    # Direct repairs already spend their full price allowance.
                    if base["rule"] == "repair" or count < 2 or count == len(strikes):
                        return base
                    kind = "lot_rate"
                    ref = abs(c.eth if down else c.basis)
                    if not 0 < ref <= MAX_DELTA:
                        return base
                    probe = super().solve(down, ref)
                    posted = probe["new_fee"]
                    if probe["debit"] or posted >= MAX_FEE:
                        return base
                    output = pos.pool.swap(ref, posted, down)[0]
                ladder = thresholds(q, reserve, down, ref)
                if not ladder or not 0 < output < ladder[-1]:
                    return base
                # Only scenarios still clearing at the first higher fee
                # participate in the incremental bargain.
                next_out = pos.pool.swap(ref, posted+1, down)[0]
                budgets = tuple(output-s+1 for s in ladder if s <= next_out)
                if not budgets:
                    return base
            selected = bargain(pos, down, ref, posted, budgets)
            new = min(MAX_FEE, fee + selected - posted)
            if new <= fee:
                return base
            out = pos.pool.swap(x, new, down)[0]
            remaining = bisect_right(strikes, out)
            if remaining < count and not down:
                # When output is ETH the size of the inventory repair itself
                # changes. Retain every cleared scenario on this side.
                new = whole_path_ceiling(pos, x, strikes[count-1], down)
                if not fee <= new < selected + fee - posted:
                    raise ArithmeticError("inconsistent threshold inverse")
                out = pos.pool.swap(x, new, down)[0]
                remaining = bisect_right(strikes, out)
            if not 0 < out < old or remaining < max(1, count-1):
                return base
            before = q.change(down, x, fee)
            after = q.change(down, x, new)
            if not after.funds(before):
                return base
            if kind == "extension" and abs(after.eth) > abs(c.eth):
                return base
            return dict(rule=kind, prior_rule=base["rule"], prior_fee=fee, new_fee=new,
                        prior_output=old, final_output=out, debit=0, cleared=count,
                        preserved=remaining, reference_input=ref, reference_fee=posted,
                        reference_selected=selected, reference_output=output,
                        reference_retained=output-pos.pool.swap(ref, selected, down)[0],
                        budgets=budgets, collectible_improvement=[a-b for a, b in zip(after, before)])
        except NoLiquidity:
            return base


class BargainEngine(EnvelopeEngine):
    def post(self, q, past):
        e = super().post(q, past)
        return Bargain(e.live, e.template, e.residual, e.previous)
