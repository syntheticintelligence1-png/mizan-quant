"""Invert integer Uniswap exact-input output at an isolated liquidity wall."""
from ..continuation.amm import PIP, Q96

MIN_FEE, MAX_FEE = 50, 50000
DYNAMIC_FEE_FLAG = 0x800000
OVERRIDE_FEE_FLAG = 0x400000
MAX256 = (1 << 256) - 1


def up(n, d):
    return (n + d - 1) // d


def required_net(s, L, out, down):
    """Least token input before LP fee producing at least out in one step.

    A raw target of zero needs no input. None indicates the asymptote.
    """
    if not (0 < s < 1 << 160 and 0 < L < 1 << 128 and out >= 0):
        raise ValueError("invalid state or target")
    if not out:
        return 0
    a = L * Q96
    if down:
        z = s - up(out * Q96, L)
        if z <= 0:
            return None
        need = up(a * (s - z), s * z)
        # getNextSqrtPriceFromAmount0RoundingUp falls back to a rounded
        # reciprocal when the denominator exceeds uint256.
        last = (MAX256 - a) // s
        return need if need <= last else max(last + 1, up(a, z) - a // s)
    remaining = a - out * s
    if remaining <= 0:
        return None
    z = up(a * s, remaining)
    if z >= 1 << 160:
        return None
    return up(L * (z - s), Q96)


def max_fee(s, L, amount, target, down):
    if amount <= 0 or amount >= 1 << 255:
        raise ValueError("need positive exact input")
    need = required_net(s, L, target, down)
    if need is None or need > amount:
        return -1
    return PIP - up(need * PIP, amount)


def price_x8(s, inverted=False):
    """MizanDynamicMath.sqrtPriceX96ToPrice1e8 for ETH/USDC."""
    if inverted:
        s = Q96 * Q96 // s
    return ((s * s // Q96) * 10**20) // Q96


def floor_fee(s, down, oracle_x8, median_x8):
    """Current hook's directional stale-gap cushion in fresh rebalance mode."""
    px = price_x8(s)
    ref = min(oracle_x8, median_x8) if down else max(oracle_x8, median_x8)
    gap = max(px - ref if down else ref - px, 0) * PIP // px
    return min(MAX_FEE, MIN_FEE + gap + gap // 20)
