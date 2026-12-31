"""All monetary state is signed ETH wei or USDC micros. No floating point."""
from dataclasses import dataclass, replace

from ..continuation.frontier import Flow
from ..native_grid.inverse import up

PRICE_SCALE = 10**20  # 1e8 price and 12 decimals between assets


def stress_price(anchors, down):
    width = anchors.high - anchors.low
    return max(0, anchors.oracle - width) if down else anchors.oracle + width


def risk_cost(delta, anchors):
    """Micros needed to make the actual balance change whole at adverse spot."""
    px = stress_price(anchors, delta.eth > 0)
    return max(0, -delta.cash - delta.eth * px // PRICE_SCALE)


@dataclass(frozen=True, slots=True)
class Cycle:
    # basis has opposite sign to outstanding ETH on normal swaps.
    eth: int = 0
    basis: int = 0
    locked: int = 0      # matched portion of a still-open cycle
    pending: int = 0     # completed cycles awaiting burn
    released: int = 0    # cumulative net gain of burned cycles, losses included
    spent: int = 0       # risk allowance consumed once, never a second wallet debit
    friction: int = 0    # conservative micro-dollar charge for remint dust

    @property
    def cash(self):
        return self.basis + self.locked + self.pending + self.released

    @property
    def available(self):
        # Recognize losses immediately. Positive incomplete cycles have no value.
        return max(0, self.released + min(0, self.pending) + min(0, self.locked)
                   - self.spent - self.friction)

    def roll(self, dust, high):
        """Call only on a full burn and remint, before the next quote."""
        if max(dust) > 0 or high <= 0:
            raise ValueError("remint cannot create tokens")
        loss = -dust.cash + up(-dust.eth * high, PRICE_SCALE)
        return replace(self, released=self.released + self.pending, pending=0,
                       friction=self.friction + loss)

    def settle(self, delta: Flow, charge=0):
        if type(charge) is not int or not 0 <= charge <= self.available:
            raise ValueError("unfunded concession")
        if any(type(x) is not int for x in delta):
            raise ValueError("integer token balances required")
        if charge and delta.eth * self.eth <= 0:
            raise ValueError("only additional exposure consumes credit")
        q, u = delta
        if not q:
            # A raw cash residual with no ETH change has no basis.
            return replace(self, pending=self.pending + u)
        if self.eth * q >= 0:
            result = replace(self, eth=self.eth + q, basis=self.basis + u,
                             spent=self.spent + charge)
        else:
            matched = min(abs(q), abs(self.eth))
            # Floor signed contributions, assign each remainder to the open lot.
            cost = self.basis * matched // abs(self.eth)
            proceeds = u * matched // abs(q)
            gain = self.locked + cost + proceeds
            closes = matched == abs(self.eth)
            result = replace(self, eth=self.eth + q,
                             basis=self.basis - cost + u - proceeds,
                             locked=0 if closes else gain,
                             pending=self.pending + (gain if closes else 0))
        if (result.cash != self.cash + u or result.eth != self.eth + q or
                (result.eth == 0 and (result.basis or result.locked))):
            raise ArithmeticError("cycle conservation failure")
        return result
