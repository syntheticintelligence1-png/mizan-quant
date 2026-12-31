"""Diagnostic only. Restore the omitted range and reroute the same parent."""
from dataclasses import replace

from ..continuation.amm import Q96
from ..lot.quote import Lot
from ..native_grid.geometry import MAX_PER_TICK, _eth, _usdc
from ..native_grid.replay import execute_native


def restore(quote):
    """Hold active liquidity, slot, cumulative growth and pricing history fixed."""
    p = quote.position
    b = p.book
    if b.bid and b.ask:
        return quote
    lo, seam, hi = (t[0] for t in b.pool.ticks)
    if not lo < p.pool.sqrt < hi or p.pool.sqrt == seam:
        return None
    bid, ask = b.bid, b.ask
    eth, cash = b.idle
    if not bid:
        if p.pool.sqrt < seam:
            return None
        bid = min(cash*Q96//(seam-lo), MAX_PER_TICK-ask)
        cash -= _usdc(lo, seam, bid, True)
    else:
        if p.pool.sqrt > seam:
            return None
        ask = min(eth*seam*hi//(Q96*(hi-seam)), MAX_PER_TICK-bid)
        eth -= _eth(seam, hi, ask, True)
    if min(bid, ask) <= 0:
        return None
    tape = ((lo, bid), (seam, ask-bid), (hi, -ask))
    mint = (b.mint[0]+b.idle[0]-eth, b.mint[1]+b.idle[1]-cash)
    book = replace(b, pool=replace(b.pool, ticks=tape), bid=bid, ask=ask,
                   idle=(eth, cash), mint=mint)
    pos = replace(p, book=book, pool=replace(p.pool, ticks=tape))
    if min(eth, cash) < 0 or not p.withdrawable().funds(pos.withdrawable()):
        raise ArithmeticError("restoration created tokens")
    # Isolate capacity. No premium for restoring the wing in the diagnosis.
    return Lot(replace(quote.original, position=pos), quote.bid, quote.ask)


def reroute(quote, ladder, down, fill):
    if quote.position.book.bid and quote.position.book.ask:
        return "two_ranges"
    full = restore(quote)
    if full is None:
        return "unavailable"
    other = execute_native(full, down, ladder)[1]
    return "same" if other == fill else "different"
