"""Maker exposure, locked balances and actual model range operations."""
from collections import Counter

from .witness import reroute
from ..continuation.amm import NoLiquidity
from ..continuation.frontier import Flow, ZERO
from ..native_grid.replay import SCALE, ratio


def observe(q, ladder, down, fill, *, restore=True):
    p = q.position
    b = p.book
    rejected = 0
    for cut in ladder.routes:
        if cut.x and cut.net is not None:
            fee = q.quote(down, cut.x)
            try:
                p.pool.swap(cut.x, fee, down)
            except NoLiquidity:
                rejected += 1
    if fill != ZERO:
        output, _ = p.pool.swap(max(fill), q.quote(down, max(fill)), down)
        if output != -min(fill):
            raise ArithmeticError("partial settlement")
    return dict(idle=b.idle, mint=b.mint, initial_root=b.pool.sqrt,
                boundaries=[p for p, _ in b.pool.ticks], rejected=rejected,
                restored=reroute(q, ladder, down, fill) if restore else "off")


def measure(r):
    wallet = Flow(**r["initial"])
    prior = count = burns = rejects = 0
    locked = free = 0
    start = None
    fixed = wallet
    witnesses = Counter()
    for row in r["ledger"]:
        t = row["cycle"]
        info = t["capital"]
        idle = Flow(*info["idle"])
        fixed = Flow(*map(min, fixed, idle))
        witnesses[info["restored"]] += 1
        mint = Flow(*info["mint"])
        walls = int(t["lower_L"] > 0) + int(t["upper_L"] > 0)
        if t["mint"]:
            if mint.after(idle) != wallet:
                raise ArithmeticError("mint accounting")
            count += walls
            burns += prior
            prior = walls
            start = info
        if not start or walls != prior or any(start[k] != info[k] for k in
                                             ("mint", "idle", "boundaries", "initial_root")):
            raise ArithmeticError("book changed between rolls")
        pre = wallet.after(Flow(*t["roll"]))
        wallet = Flow(*t["wallet"])
        if not idle.funds(ZERO) or not pre.funds(idle) or not wallet.funds(idle):
            raise ArithmeticError("unfunded reserve")
        price = row["reference_micro"]
        locked += pre.gain(price) - idle.gain(price)
        free += idle.gain(price)
        rejects += info["rejected"]
    denom = len(r["ledger"]) * SCALE
    # Removing constant balances is safe for a frozen instruction sequence
    # iff each mint can still pay for both ranges without them.
    first = r["ledger"][0]["reference_micro"]
    return dict(fixed_idle=fixed._asdict(), fixed_idle_initial_usd=ratio(fixed.gain(first), SCALE),
                restored=dict(witnesses), mint_calls=count, burn_calls=burns, modify_calls=count+burns,
                calls_with_exit=count+burns+prior, rejected_probes=rejects,
                mean_idle_usd=ratio(free, denom), mean_committed_usd=ratio(locked, denom),
                committed_sum=locked, idle_sum=free, denominator=denom)
