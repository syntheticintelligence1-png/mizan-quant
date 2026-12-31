"""Keep a fixed reserve outside the pool and transport quotes to funded liquidity."""
from dataclasses import dataclass, replace

from ..compact.book import Compact, compact, renew
from ..continuation.amm import PIP, Q96, NoLiquidity, Pool
from ..continuation.frontier import Flow, WEI, ZERO
from ..native_grid.centered import Offset
from ..native_grid.geometry import _eth, _usdc, MAX_DELTA
from ..native_grid.inverse import MAX_FEE, OVERRIDE_FEE_FLAG, floor_fee
from ..native_grid.portfolio import Position
from ..native_grid.replay import difference
from ..native_grid.schedule import whole_path_ceiling
from ..realized.cycle import risk_cost


def allocate(book, wallet, reserve):
    """Largest feasible liquidity for the same single range, capped at the template."""
    if not reserve.funds(ZERO) or not wallet.funds(reserve):
        raise ValueError("invalid reserve")
    if Flow(*book.idle).funds(reserve):
        return book
    if book.bid and book.ask:
        raise NoLiquidity("two-range replacement needs reserved funds")
    root = book.pool.sqrt
    lo, seam, hi = (t[0] for t in book.pool.ticks)
    low, high = (lo, seam) if book.bid else (seam, hi)
    if not low < root < high:
        raise NoLiquidity("expected an interior cell")
    budget = difference(wallet, reserve)
    L = min(book.pool.liquidity, budget.eth * root * high // (Q96 * (high-root)),
            budget.cash * Q96 // (root-low))
    if L <= 0:
        raise NoLiquidity("insufficient active capital")
    mint = Flow(_eth(root, high, L, True), _usdc(low, root, L, True))
    idle = difference(wallet, mint)
    if not idle.funds(reserve):
        raise ArithmeticError("reserve consumed")
    bid, ask = (L, 0) if book.bid else (0, L)
    pool = Pool(root, L, ((lo, bid), (seam, ask-bid), (hi, -ask)))
    return Offset(pool, idle, mint, bid, ask, book.tick)


def opening(book, wallet, history, mark):
    """Cover the largest past USDC-in leg in ETH at the opening prior mark."""
    if book.bid and book.ask:
        return ZERO
    peak = max((o.micros for o in history if not o.buy), default=0)
    if not peak or peak * WEI >= wallet.eth * mark:
        return ZERO
    # Down-round the marked amount. Also set aside any unspent quote asset.
    eth = peak * WEI // mark
    try:
        funded = allocate(book, wallet, Flow(eth, 0))
    except NoLiquidity:
        return ZERO
    return Flow(eth, funded.idle[1])


class Funded(Compact):
    """When both ranges are needed, charge for the rival leg only out of spare slack."""
    __slots__ = ()

    def solve(self, down, x):
        t = super().solve(down, x)
        if t["rule"] != "retained":
            return t
        toll = (self.bid if down else self.ask).toll
        goal = t["final_output"] - toll
        if goal <= t["bound"]:
            return t
        fee = min(MAX_FEE, whole_path_ceiling(self.position, x, goal, down))
        if fee <= t["new_fee"]:
            return t
        out = self.position.pool.swap(x, fee, down)[0]
        if not goal <= out <= t["final_output"]:
            raise ArithmeticError("threshold violation")
        t.update(rule="both_costs", compact_fee=t["new_fee"], compact_output=t["final_output"],
                 new_fee=fee, final_output=out, goal=goal, error=out-goal, rival_budget=toll)
        return t


def cap_fee(pos, down, x, ceiling, minimum):
    """Smallest admissible fee below the output cap for a one-cell full input."""
    if pos.book.bid and pos.book.ask:
        raise ValueError("one active range required")
    if not 0 <= ceiling < MAX_DELTA:
        raise ValueError("invalid output cap")
    # Check that the floor itself fills before inverting. This avoids
    # interpreting a capacity failure as a zero-pip solution.
    natural = pos.pool.swap(x, minimum, down)[0]
    if natural <= ceiling:
        return minimum
    limit = whole_path_ceiling(pos, x, ceiling+1, down)
    if limit < minimum:
        raise ArithmeticError("reachable ceiling missed")
    if limit >= MAX_FEE:
        raise NoLiquidity("cap unreachable within fee bounds")
    return limit+1


@dataclass(frozen=True, slots=True)
class Transport:
    live: Funded
    template: Compact
    residual: bool = True

    @property
    def position(self):
        return self.live.position

    def solve(self, down, x):
        if self.position == self.template.position:
            return self.live.solve(down, x)
        q = self.live.original
        a = q.anchors
        prior = self.template.solve(down, x)
        f = prior["new_fee"]
        try:
            raw = self.template.position.pool.swap(x, f, down)[0]
            if not 0 < raw < MAX_DELTA:
                return self.live.solve(down, x)
            # A partial buyback leaves r/y of the short lot uncovered.
            # Reserve the same fraction of one output pip for rounding.
            penalty = 0
            if self.residual and down and prior["rule"] == "lot":
                y = -q.cycle.eth
                if not 0 < x <= y:
                    raise ArithmeticError("invalid closing leg")
                penalty = raw * (y-x) // (PIP*y)
            floor = floor_fee(self.position.pool.sqrt, down, a.oracle, a.median)
            fee = cap_fee(self.position, down, x, raw-penalty, floor)
            out = self.position.pool.swap(x, fee, down)[0]
            debit = 0
            if prior["debit"]:
                delta = q.change(down, x, fee)
                debit = risk_cost(delta, a)
                if delta.eth * q.cycle.eth <= 0 or debit > q.cycle.available:
                    return self.live.solve(down, x)
            if out > raw-penalty:
                raise ArithmeticError("unfunded output")
            return dict(rule="transport", reference_fee=f, reference_output=raw,
                        residual=penalty, floor=floor, new_fee=fee, final_output=out,
                        debit=debit, reference_rule=prior["rule"])
        except NoLiquidity:
            return self.live.solve(down, x)

    def quote(self, down, x):
        return self.solve(down, x)["new_fee"]

    def override(self, down, x):
        return self.quote(down, x) | OVERRIDE_FEE_FLAG

    def decision(self, down, x):
        t = self.solve(down, x)
        return t["new_fee"], t["debit"]

    def audit(self, down, x):
        return self.solve(down, x)


class Engine:
    """One instance per route path. Probes are pure. Advance once on selection."""
    def __init__(self, residual=True):
        self.reserve = None
        self.template = None
        self.residual = residual

    def gate(self, a, m, w, h, c, pos):
        if not renew(a, m, w, h, c, pos):
            return False
        try:
            allocate(compact(a, m, w, h, c), w, self.reserve)
        except NoLiquidity:
            return False
        return True

    def mint(self, a, m, w, h, c):
        b = compact(a, m, w, h, c)
        if self.reserve is None:
            self.reserve = opening(b, w, h, m.mark)
        live = allocate(b, w, self.reserve)
        self.template = Position(b, b.pool)
        return live

    def post(self, q, past):
        virtual = replace(q, position=self.template)
        return Transport(Funded.post(q, past), Compact.post(virtual, past), self.residual)

    def advance(self, q, down, fill, nxt):
        if q.position == q.template.position:
            self.template = nxt
            return
        if fill == ZERO:
            return
        x = max(fill)
        try:
            fee = q.template.quote(down, x)
            self.template = self.template.settle(x, fee, down)[1]
        except NoLiquidity:
            # No template settlement. Synchronize with funded state.
            self.template = nxt
