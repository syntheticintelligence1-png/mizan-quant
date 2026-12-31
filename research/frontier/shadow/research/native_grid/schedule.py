"""A single scalar override shared by every parent and router sampling grid."""
from dataclasses import dataclass

from ..continuation.amm import NoLiquidity, PIP, Q96
from ..continuation.frontier import WEI
from ..continuation.replay import Market
from .inverse import up, price_x8, floor_fee, required_net, MAX_FEE, OVERRIDE_FEE_FLAG
from .geometry import MAX_DELTA
from .portfolio import Position, net_to_edge


def whole_path_ceiling(position, amount, goal, down):
    """Greatest integer pip fee with enough reach, allowing one seam crossing.

    Pips apply to each step separately. The prefix requires a rounded gross
    input. For the final step invert the target once, then solve the integer
    sum of rounded gross inputs. The two ceilings add at most one raw unit.
    """
    if (type(amount) is not int or type(goal) is not int or type(down) is not bool
            or not 0 < amount <= MAX_DELTA or not 0 < goal <= MAX_DELTA):
        raise ValueError("positive input and target required")
    needs = []
    for s, t, L, _ in position.legs(down):
        if not L:
            continue
        reach = (L*(s-t)//Q96 if down else L*Q96*(t-s)//(s*t))
        if reach >= goal:
            needs.append(required_net(s, L, goal, down))
            break
        goal -= reach
        needs.append(net_to_edge(s, t, L, down))
    else:
        return -1
    retained = up(sum(needs) * PIP, amount)
    if retained > PIP:
        return -1
    if sum(up(v*PIP, retained) for v in needs) > amount:
        jumps = []
        for v in needs:
            gross = up(v*PIP, retained)
            if gross > 1:
                jumps.append(up(v*PIP, gross - 1))
        if not jumps or min(jumps) > PIP:
            return -1
        retained = min(jumps)
    # Higher fees miss the target. Lower fees only decrease gross capacity.
    capacity = sum(up(net_to_edge(s, t, L, down)*PIP, retained)
                   for s, t, L, _ in position.legs(down) if L)
    return PIP - retained if amount <= capacity else -1


@dataclass(frozen=True, slots=True)
class Anchors:
    oracle: int
    median: int
    low: int
    high: int
    target_sqrt: int

    @classmethod
    def read(cls, market: Market):
        if len(market.rivals) != 3:
            raise ValueError("three prior anchors required")
        roots = [pool.sqrt if eth0 else Q96**2 // pool.sqrt
                 for _, pool, _, eth0 in market.rivals]
        prices = [price_x8(s) for s in sorted(roots)]
        if prices[0] <= 0:
            raise ValueError("invalid anchor")
        return cls(price_x8(roots[0]), prices[1], prices[0], prices[2], sorted(roots)[1])


@dataclass(frozen=True, slots=True)
class Schedule:
    """A prior-state offer. Only direction and the local leg size arrive later."""
    position: Position
    market: Market
    anchors: Anchors
    floor_only: bool = False
    net_eth_flow: int = 0

    def quote(self, down: bool, amount: int) -> int:
        if type(amount) is not int or not 0 < amount <= MAX_DELTA or type(down) is not bool:
            raise ValueError("invalid exact input")
        p, m, a = self.position, self.market, self.anchors
        floor = floor_fee(p.pool.sqrt, down, a.oracle, a.median)
        if self.floor_only:
            return floor
        try:
            natural = p.pool.swap(amount, floor, down)[0]
        except NoLiquidity:
            # Still a scalar fee. The router checks full execution separately.
            return MAX_FEE
        rival = 0
        for _, pool, fee, eth0 in m.rivals:
            try:
                rival = max(rival, pool.swap(amount, fee, down == eth0)[0])
            except NoLiquidity:
                continue
        if not rival or not natural:
            return MAX_FEE
        # Lower median from past samples, never the current transaction's gas.
        premium = 30_000 * m.gas_wei
        threshold = rival + (up(premium*m.mark, WEI) if down else premium) + 1
        # USD per ETH uses 8 price decimals plus the 12-decimal token gap.
        fair = amount*a.oracle // 10**20 if down else amount*10**20 // a.oracle
        stress = amount*a.low // 10**20 if down else amount*10**20 // a.high
        cap = min(natural, up(fair + stress, 2))
        # A repeat in the existing direction must earn the whole anchor
        # spread. Express the stressed exchange rate in input/output units
        # before inversion. Inventory is cumulative gross executed ETH flow,
        # unaffected by dust at book changes or mark-to-market moves.
        if (self.net_eth_flow > 0 and down) or (self.net_eth_flow < 0 and not down):
            width = a.high - a.low
            insured = (amount*max(0, a.oracle - width) // 10**20 if down else
                       amount*10**20 // (a.oracle + width))
            cap = min(cap, insured)
        if not cap:
            return MAX_FEE
        # Clear at the threshold when all references cover it. Otherwise
        # share the contested interval, subject to the output cap. Invert
        # cap+1 as well, since a whole pip can step over the cap.
        goal = min(cap, threshold if stress >= threshold else up(threshold + cap, 2))
        ceiling = whole_path_ceiling(p, amount, goal, down)
        first_safe = (0 if cap == natural else
                      whole_path_ceiling(p, amount, cap + 1, down) + 1)
        return min(MAX_FEE, max(floor, first_safe, ceiling))

    def override(self, down: bool, amount: int) -> int:
        return self.quote(down, amount) | OVERRIDE_FEE_FLAG
