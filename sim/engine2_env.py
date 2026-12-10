"""Canonical Locked Non-Convex Discontinuous Hook Split-Arb Benchmark (Engine 2).

Models zero-capital Uniswap v4 Flash Accounting (unlock() -> swap() -> settle()/take())
atomic arbitrage across 6-12 parallel heterogeneous venues per state shock, featuring:
  1. Multi-tick Uniswap v3 concentrated liquidity pools (piecewise concave kinks)
  2. Step-jump dynamic volatility-fee hooks (discontinuous downward cliffs at theta)
  3. afterSwap hidden limit-order trigger hooks (discontinuous upward S-curve jumps)
  4. Two-tier asymmetric custom-accounting rebate hooks (non-concave pockets + clamps)
  5. Per-venue fixed gas costs g_p * I[x_p > 0] (cardinality-constrained MINLP)

Economic competition model (verified late-2026 builder auction):
  - A competing legacy smooth/greedy searcher runs on every shock.
  - On the profit segment both bots see (legacy_profit), fierce PGA/builder competition
    leaves only 15% net share (85% surrendered to builder/OFA).
  - On incremental non-convex alpha (solver_profit - legacy_profit > 0), you outbid
    legacy by $0.05 and capture the incremental surplus minus gas and latency decay!
  - Hard latency pressure: solves slower than 1.0 ms incur exponential block-miss decay.
"""
from __future__ import annotations

from dataclasses import dataclass
from typing import Any
import os
import time
import math
import numpy as np


@dataclass(frozen=True)
class PoolSpec:
    pool_id: int
    kind: str  # "v3_multitick", "v4_step_fee", "v4_afterswap_limit", "v4_rebate_tier"
    x_max: float
    gas_usd: float
    # Common base curve parameters: y = r0 * L * x / (L + x) * (1 - fee) + piecewise mods
    base_rate: float
    depth_L: float
    fee_low: float
    fee_high: float
    # Discontinuity / kink coordinates (sorted ascending within (0, x_max))
    kinks: tuple[float, ...]
    # Extra params per kind:
    # - v3_multitick: tick depths (L1, L2, L3) and rates (r1, r2, r3)
    # - v4_step_fee: jumps from fee_low to fee_high strictly for x > kinks[0]
    # - v4_afterswap_limit: unlocking x >= kinks[0] releases bonus_y hidden limit liquidity
    # - v4_rebate_tier: poor rate for x < kinks[0], bonus rate in [kinks[0], kinks[1]], clamp > kinks[1]
    extra: tuple[float, ...]


@dataclass(frozen=True)
class ShockInstance:
    shock_id: int
    regime: str
    pools: tuple[PoolSpec, ...]
    back_rate: float      # Reference back-leg exit price (USD of Token A per unit Token B)
    back_depth: float     # Concave back-leg depth L_b: R_back(Y) = back_rate * L_b * Y / (L_b + Y)
    base_tx_gas_usd: float
    shocks_per_day_weight: float


def eval_pool_scalar(pool: PoolSpec, x: float) -> float:
    """Exact deterministic EVM-equivalent transfer function Phi_p(x) for one venue."""
    if x <= 0.0:
        return 0.0
    x = min(float(x), pool.x_max)
    k = pool.kind

    if k == "v3_multitick":
        # 3-tick piecewise constant-product curve: extra = (r1, L1, r2, L2, r3, L3)
        b1, b2 = pool.kinks[0], pool.kinks[1]
        r1, L1, r2, L2, r3, L3 = pool.extra
        f = 1.0 - pool.fee_low
        y = 0.0
        # Tick 1: [0, b1]
        dx1 = min(x, b1)
        y += f * r1 * (L1 * dx1) / (L1 + dx1)
        if x > b1:
            dx2 = min(x - b1, b2 - b1)
            y += f * r2 * (L2 * dx2) / (L2 + dx2)
        if x > b2:
            dx3 = x - b2
            y += f * r3 * (L3 * dx3) / (L3 + dx3)
        return y

    if k == "v4_step_fee":
        # Discontinuous downward fee cliff when x > theta (applies fee_high to whole swap)
        theta = pool.kinks[0]
        fee = pool.fee_low if x <= theta else pool.fee_high
        eff_x = x * (1.0 - fee)
        return pool.base_rate * (pool.depth_L * eff_x) / (pool.depth_L + eff_x)

    if k == "v4_afterswap_limit":
        # Crossing x >= theta triggers afterSwap resting limit block (upward non-convex jump!)
        # extra = (bonus_y, limit_rate, limit_depth)
        theta = pool.kinks[0]
        bonus_y, lim_rate, lim_L = pool.extra
        x_pre = min(x, theta)
        eff_pre = x_pre * (1.0 - pool.fee_low)
        y_pre = pool.base_rate * (pool.depth_L * eff_pre) / (pool.depth_L + eff_pre)
        if x < theta:
            return y_pre
        # Trigger fires: discrete resting limit bonus + deeper post-trigger curve on (x - theta) ONLY
        dx_post = (x - theta) * (1.0 - pool.fee_low)
        y_post = lim_rate * (lim_L * dx_post) / (lim_L + dx_post)
        return y_pre + bonus_y + y_post

    if k == "v4_rebate_tier":
        # Non-concave 3-segment hook: steep penalty below k0, volume rebate in [k0, k1], clamped above k1
        # extra = (rebate_mult, clamp_rate)
        k0, k1 = pool.kinks[0], pool.kinks[1]
        rebate_mult, clamp_rate = pool.extra
        if x < k0:
            eff_x = x * (1.0 - pool.fee_high)
            return pool.base_rate * (pool.depth_L * eff_x) / (pool.depth_L + eff_x)
        elif x <= k1:
            # Volume rebate applies retroactively to swap inside sweet-spot tier!
            eff_x = x * (1.0 - pool.fee_low)
            return (pool.base_rate * rebate_mult) * (pool.depth_L * eff_x) / (pool.depth_L + eff_x)
        else:
            # Above virtual-reserve clamp k1: marginal output drops sharply
            eff_k1 = k1 * (1.0 - pool.fee_low)
            y_k1 = (pool.base_rate * rebate_mult) * (pool.depth_L * eff_k1) / (pool.depth_L + eff_k1)
            dx = x - k1
            return y_k1 + clamp_rate * (0.25 * pool.depth_L * dx) / (0.25 * pool.depth_L + dx)

    raise ValueError(f"Unknown pool kind: {k}")


def eval_pool_vec(pool: PoolSpec, xs: np.ndarray) -> np.ndarray:
    """Vectorized exact transfer function Phi_p(xs) for fast NumPy solvers & oracle."""
    x = np.clip(np.asarray(xs, dtype=np.float64), 0.0, pool.x_max)
    k = pool.kind

    if k == "v3_multitick":
        b1, b2 = pool.kinks[0], pool.kinks[1]
        r1, L1, r2, L2, r3, L3 = pool.extra
        f = 1.0 - pool.fee_low
        dx1 = np.minimum(x, b1)
        dx2 = np.clip(x - b1, 0.0, b2 - b1)
        dx3 = np.maximum(x - b2, 0.0)
        y = (
            f * r1 * (L1 * dx1) / (L1 + dx1)
            + f * r2 * (L2 * dx2) / (L2 + dx2)
            + f * r3 * (L3 * dx3) / (L3 + dx3)
        )
        return np.where(xs <= 0.0, 0.0, y)

    if k == "v4_step_fee":
        theta = pool.kinks[0]
        fee = np.where(x <= theta, pool.fee_low, pool.fee_high)
        eff_x = x * (1.0 - fee)
        y = pool.base_rate * (pool.depth_L * eff_x) / (pool.depth_L + eff_x)
        return np.where(xs <= 0.0, 0.0, y)

    if k == "v4_afterswap_limit":
        theta = pool.kinks[0]
        bonus_y, lim_rate, lim_L = pool.extra
        x_pre = np.minimum(x, theta)
        eff_pre = x_pre * (1.0 - pool.fee_low)
        y_pre = pool.base_rate * (pool.depth_L * eff_pre) / (pool.depth_L + eff_pre)
        dx_post = np.maximum(x - theta, 0.0) * (1.0 - pool.fee_low)
        y_post = lim_rate * (lim_L * dx_post) / (lim_L + dx_post)
        y = np.where(x >= theta, y_pre + bonus_y + y_post, y_pre)
        return np.where(xs <= 0.0, 0.0, y)

    if k == "v4_rebate_tier":
        k0, k1 = pool.kinks[0], pool.kinks[1]
        rebate_mult, clamp_rate = pool.extra
        eff_lo = x * (1.0 - pool.fee_high)
        y_lo = pool.base_rate * (pool.depth_L * eff_lo) / (pool.depth_L + eff_lo)
        eff_mid = x * (1.0 - pool.fee_low)
        y_mid = (pool.base_rate * rebate_mult) * (pool.depth_L * eff_mid) / (pool.depth_L + eff_mid)
        eff_k1 = k1 * (1.0 - pool.fee_low)
        y_k1 = (pool.base_rate * rebate_mult) * (pool.depth_L * eff_k1) / (pool.depth_L + eff_k1)
        dx = np.maximum(x - k1, 0.0)
        y_hi = y_k1 + clamp_rate * (0.25 * pool.depth_L * dx) / (0.25 * pool.depth_L + dx)
        y = np.where(x < k0, y_lo, np.where(x <= k1, y_mid, y_hi))
        return np.where(xs <= 0.0, 0.0, y)

    raise ValueError(f"Unknown pool kind: {k}")


def eval_shock_profit(shock: ShockInstance, alloc: np.ndarray) -> float:
    """Exact net arbitrage profit (USD) of split allocation x under 0%-fee flash accounting."""
    x = np.asarray(alloc, dtype=np.float64)
    if x.shape != (len(shock.pools),):
        raise ValueError(f"Allocation shape {x.shape} != ({len(shock.pools)},)")
    if np.any(~np.isfinite(x)) or np.any(x < -1e-9):
        return -1e6
    x = np.maximum(x, 0.0)

    total_x = 0.0
    total_y = 0.0
    active_gas = 0.0
    active_cnt = 0
    for i, pool in enumerate(shock.pools):
        xi = float(min(x[i], pool.x_max))
        if xi > 1e-6:
            total_x += xi
            total_y += eval_pool_scalar(pool, xi)
            active_gas += pool.gas_usd
            active_cnt += 1

    if active_cnt == 0 or total_y <= 0.0:
        return 0.0
    back_out = shock.back_rate * (shock.back_depth * total_y) / (shock.back_depth + total_y)
    return float(back_out - total_x - active_gas - shock.base_tx_gas_usd)


def solve_legacy_competing_bot(shock: ShockInstance) -> tuple[np.ndarray, float]:
    """Realistic late-2026 legacy searcher: greedy marginal-rate + 1D unimodal ternary search.

    Represents standard convex/unimodal routers that:
      - Estimate pool quality from small-x marginal rate (misses afterSwap triggers & rebate tiers!)
      - Run smooth ternary search on total size (falls off step-fee cliffs!)
      - Do not perform global cardinality/non-convex optimization.
    """
    m = len(shock.pools)
    # Probe small marginal rate at x=100 USD
    eps = 100.0
    m_rates = np.array([eval_pool_scalar(p, eps) / eps for p in shock.pools], dtype=np.float64)
    # Keep top-3 pools with marginal rate * back_rate > 1.0005
    order = np.argsort(-m_rates)
    active = [idx for idx in order[:4] if m_rates[idx] * shock.back_rate > 1.0003]
    if not active:
        return np.zeros(m, dtype=np.float64), 0.0

    # Allocate proportionally to depth_L among active pools, optimize scalar scale s via ternary search
    weights = np.zeros(m, dtype=np.float64)
    for idx in active:
        weights[idx] = shock.pools[idx].depth_L * max(0.0, m_rates[idx] * shock.back_rate - 1.0)
    wsum = float(weights.sum())
    if wsum <= 0.0:
        return np.zeros(m, dtype=np.float64), 0.0
    weights /= wsum

    hi = sum(shock.pools[idx].x_max for idx in active)
    lo = 0.0
    for _ in range(18):
        m1 = lo + (hi - lo) / 3.0
        m2 = hi - (hi - lo) / 3.0
        a1 = np.array([min(m1 * weights[i], shock.pools[i].x_max) for i in range(m)])
        a2 = np.array([min(m2 * weights[i], shock.pools[i].x_max) for i in range(m)])
        if eval_shock_profit(shock, a1) < eval_shock_profit(shock, a2):
            lo = m1
        else:
            hi = m2
    s_best = 0.5 * (lo + hi)
    alloc = np.array([min(s_best * weights[i], shock.pools[i].x_max) for i in range(m)])
    prof = eval_shock_profit(shock, alloc)
    if prof <= 0.0:
        return np.zeros(m, dtype=np.float64), 0.0
    return alloc, prof


def solve_offline_exact_oracle(shock: ShockInstance) -> tuple[np.ndarray, float]:
    """High-precision offline global non-convex oracle (cached once, never used at runtime).

    Exploits exact Lagrangian decomposition across venues parameterized by back-leg
    shadow price lambda = R'_back(Y) in [1/max_rate, back_rate], plus exact 1D global
    maximization over every smooth segment and kink boundary per pool, plus coordinate
    ascent polishing around all top candidates!
    """
    m = len(shock.pools)
    # Build rich per-pool candidate grid including exact kink boundaries (theta-eps, theta, theta+eps)
    pool_grids: list[np.ndarray] = []
    pool_ys: list[np.ndarray] = []
    for p in shock.pools:
        base_g = np.concatenate([
            np.array([0.0]),
            np.geomspace(25.0, p.x_max, 90),
            np.linspace(0.0, p.x_max, 60),
        ])
        kink_pts = []
        for kv in p.kinks:
            for delta in (-1e-3, -1e-6, 0.0, 1e-6, 1e-3):
                pt = kv + delta
                if 0.0 < pt <= p.x_max:
                    kink_pts.append(pt)
        g = np.unique(np.concatenate([base_g, np.array(kink_pts, dtype=np.float64)]))
        pool_grids.append(g)
        pool_ys.append(eval_pool_vec(p, g))

    best_alloc = np.zeros(m, dtype=np.float64)
    best_prof = 0.0

    # Sweep dual shadow price lambda = R'_back(Y) densely across [0.85 * back_rate, back_rate]
    lambdas = np.linspace(0.84 * shock.back_rate, 1.00 * shock.back_rate, 85)
    top_candidates: list[np.ndarray] = []
    for lam in lambdas:
        alloc = np.zeros(m, dtype=np.float64)
        for i, p in enumerate(shock.pools):
            g = pool_grids[i]
            y = pool_ys[i]
            # Per-pool Lagrangian objective: lam * y - x - gas * I[x > 0]
            obj = lam * y - g - np.where(g > 0.0, p.gas_usd, 0.0)
            j_best = int(np.argmax(obj))
            if obj[j_best] > 0.0:
                alloc[i] = g[j_best]
        prof = eval_shock_profit(shock, alloc)
        if prof > best_prof:
            best_prof = prof
            best_alloc = alloc.copy()
        if prof > 0.0:
            top_candidates.append(alloc)

    # Coordinate-wise exact discrete polish on top 8 candidates (resolves non-convex duality gaps!)
    scored = sorted(top_candidates, key=lambda a: eval_shock_profit(shock, a), reverse=True)[:8]
    if not scored:
        scored = [np.zeros(m, dtype=np.float64)]

    for cand in scored:
        cur = cand.copy()
        cur_p = eval_shock_profit(shock, cur)
        for _pass in range(4):
            improved = False
            # Precompute totals
            ys_cur = np.array([eval_pool_scalar(shock.pools[i], cur[i]) for i in range(m)])
            tot_x = float(cur.sum())
            tot_y = float(ys_cur.sum())
            tot_g = float(sum(shock.pools[i].gas_usd for i in range(m) if cur[i] > 1e-6))
            for i, p in enumerate(shock.pools):
                rem_x = tot_x - cur[i]
                rem_y = tot_y - ys_cur[i]
                rem_g = tot_g - (p.gas_usd if cur[i] > 1e-6 else 0.0)
                g = pool_grids[i]
                y = pool_ys[i]
                new_y = rem_y + y
                new_x = rem_x + g
                new_g = rem_g + np.where(g > 1e-6, p.gas_usd, 0.0)
                back_out = shock.back_rate * (shock.back_depth * new_y) / (shock.back_depth + new_y)
                profs = back_out - new_x - new_g - shock.base_tx_gas_usd
                j = int(np.argmax(profs))
                if float(profs[j]) > cur_p + 1e-5:
                    cur_p = float(profs[j])
                    cur[i] = float(g[j])
                    ys_cur[i] = float(y[j])
                    tot_x = float(new_x[j])
                    tot_y = float(new_y[j])
                    tot_g = float(new_g[j])
                    improved = True
            if not improved:
                break
        if cur_p > best_prof:
            best_prof = cur_p
            best_alloc = cur.copy()

    return best_alloc, best_prof


def generate_engine2_suite(split: str = "dev") -> list[ShockInstance]:
    """Generate 400 deterministic non-convex multi-venue arbitrage shocks (100 per regime).

    split='dev' uses seeds 1101..1104; split='holdout' uses completely unseen seeds 2101..2104.
    """
    base_seed = 1100 if split == "dev" else 2100
    regime_specs = [
        ("A_elysium_normal", base_seed + 1, 0.40, 3.0),   # (name, seed, base_gas, shocks/day equiv)
        ("B_flash_crash", base_seed + 2, 0.70, 2.0),
        ("C_unichain_tee", base_seed + 3, 0.55, 3.0),
        ("D_mixed_vol_tier1", base_seed + 4, 0.35, 2.0),
    ]
    shocks: list[ShockInstance] = []
    sid = 0
    for rname, rseed, base_gas, spd in regime_specs:
        rng = np.random.default_rng(rseed)
        # Weight each shock so 100 shocks average to realistic daily opportunity flow (~10 shocks/day total)
        shock_daily_w = spd / 100.0
        for _ in range(100):
            m = int(rng.integers(9, 13))  # 9 to 12 parallel venues per shock
            # Back-leg price shock magnitude: +40 bps to +130 bps
            shock_bps = rng.uniform(60.0, 155.0) if rname == "B_flash_crash" else rng.uniform(40.0, 110.0)
            back_rate = 1.0 + shock_bps * 1e-4
            # Strongly coupled concave back-leg ($1.2M-$3.8M): summing 10 pools (~$150k-$400k)
            # heavily bends the back-leg price so standalone greedy severely over-allocates!
            back_depth = float(rng.uniform(1_200_000.0, 3_800_000.0))

            pools: list[PoolSpec] = []
            kinds = ["v3_multitick", "v4_step_fee", "v4_afterswap_limit", "v4_rebate_tier"]
            chosen_kinds = [kinds[i % 4] for i in range(4)] + list(
                rng.choice(kinds, size=m - 4, p=[0.20, 0.30, 0.25, 0.25])
            )
            rng.shuffle(chosen_kinds)

            for pid, kind in enumerate(chosen_kinds):
                x_max = float(rng.uniform(22_000.0, 85_000.0))
                gas_usd = float(rng.uniform(1.20, 6.50))
                depth_L = float(rng.uniform(900_000.0, 4_200_000.0))

                if kind == "v3_multitick":
                    b1 = x_max * float(rng.uniform(0.20, 0.38))
                    b2 = x_max * float(rng.uniform(0.55, 0.78))
                    r1 = float(rng.uniform(0.9960, 1.0005))
                    r2 = r1 * float(rng.uniform(0.9950, 0.9990))
                    r3 = r2 * float(rng.uniform(0.9930, 0.9980))
                    L1 = depth_L * float(rng.uniform(0.5, 1.2))
                    L2 = depth_L * float(rng.uniform(0.7, 1.8))
                    L3 = depth_L * float(rng.uniform(0.4, 1.2))
                    pools.append(PoolSpec(
                        pool_id=pid, kind=kind, x_max=x_max, gas_usd=gas_usd,
                        base_rate=r1, depth_L=depth_L,
                        fee_low=float(rng.uniform(0.0004, 0.0018)), fee_high=0.0030,
                        kinks=(b1, b2), extra=(r1, L1, r2, L2, r3, L3),
                    ))
                elif kind == "v4_step_fee":
                    theta = x_max * float(rng.uniform(0.16, 0.52))
                    base_rate = float(rng.uniform(0.9980, 1.0022))
                    fee_low = float(rng.uniform(0.0003, 0.0008))
                    fee_high = float(rng.uniform(0.0065, 0.0160))
                    pools.append(PoolSpec(
                        pool_id=pid, kind=kind, x_max=x_max, gas_usd=gas_usd,
                        base_rate=base_rate, depth_L=depth_L,
                        fee_low=fee_low, fee_high=fee_high,
                        kinks=(theta,), extra=(),
                    ))
                elif kind == "v4_afterswap_limit":
                    theta = x_max * float(rng.uniform(0.18, 0.45))
                    base_rate = float(rng.uniform(0.9910, 0.9960))
                    shallow_L = depth_L * float(rng.uniform(0.18, 0.42))
                    bonus_bps = float(rng.uniform(45.0, 105.0))
                    bonus_y = theta * bonus_bps * 1e-4
                    lim_rate = float(rng.uniform(0.9975, 1.0015))
                    lim_L = depth_L * float(rng.uniform(0.6, 1.5))
                    pools.append(PoolSpec(
                        pool_id=pid, kind=kind, x_max=x_max, gas_usd=gas_usd,
                        base_rate=base_rate, depth_L=shallow_L,
                        fee_low=float(rng.uniform(0.0004, 0.0012)), fee_high=0.0030,
                        kinks=(theta,), extra=(bonus_y, lim_rate, lim_L),
                    ))
                elif kind == "v4_rebate_tier":
                    k0 = x_max * float(rng.uniform(0.20, 0.36))
                    k1 = x_max * float(rng.uniform(0.55, 0.80))
                    base_rate = float(rng.uniform(0.9940, 0.9982))
                    fee_high = float(rng.uniform(0.0045, 0.0085))
                    fee_low = float(rng.uniform(0.0002, 0.0006))
                    rebate_mult = float(rng.uniform(1.0025, 1.0075))
                    clamp_rate = base_rate * float(rng.uniform(0.9850, 0.9920))
                    pools.append(PoolSpec(
                        pool_id=pid, kind=kind, x_max=x_max, gas_usd=gas_usd,
                        base_rate=base_rate, depth_L=depth_L,
                        fee_low=fee_low, fee_high=fee_high,
                        kinks=(k0, k1), extra=(rebate_mult, clamp_rate),
                    ))

            shocks.append(ShockInstance(
                shock_id=sid,
                regime=rname,
                pools=tuple(pools),
                back_rate=back_rate,
                back_depth=back_depth,
                base_tx_gas_usd=base_gas,
                shocks_per_day_weight=shock_daily_w,
            ))
            sid += 1

    return shocks


def load_or_compute_oracle(shocks: list[ShockInstance], split: str = "dev") -> tuple[np.ndarray, np.ndarray]:
    """Return cached (oracle_profits, legacy_profits) arrays for exact evaluation."""
    cache_dir = os.path.join("sim", "cache")
    os.makedirs(cache_dir, exist_ok=True)
    cache_path = os.path.join(cache_dir, f"engine2_oracle_{split}.npz")
    if os.path.exists(cache_path):
        d = np.load(cache_path)
        if len(d["oracle_profits"]) == len(shocks):
            return d["oracle_profits"], d["legacy_profits"]

    oracle_profits = np.zeros(len(shocks), dtype=np.float64)
    legacy_profits = np.zeros(len(shocks), dtype=np.float64)
    for idx, sh in enumerate(shocks):
        _, op = solve_offline_exact_oracle(sh)
        _, lp = solve_legacy_competing_bot(sh)
        oracle_profits[idx] = max(op, lp, 0.0)
        legacy_profits[idx] = max(lp, 0.0)

    np.savez(cache_path, oracle_profits=oracle_profits, legacy_profits=legacy_profits)
    return oracle_profits, legacy_profits


def evaluate_engine2_solver(solver: Any, shocks: list[ShockInstance], split: str = "dev") -> dict[str, Any]:
    """Run Engine 2 solver across all 400 non-convex shocks with real wall-clock latency & builder auction."""
    oracle_profits, legacy_profits = load_or_compute_oracle(shocks, split=split)

    # Warm-up call on first shock so JIT / module init doesn't skew latency
    _ = solver.solve(shocks[0])

    n = len(shocks)
    solver_profits = np.zeros(n, dtype=np.float64)
    net_auction_usd = np.zeros(n, dtype=np.float64)
    latencies_ms = np.zeros(n, dtype=np.float64)
    capture_ratios = []
    daily_net_usd = 0.0
    per_regime_daily: dict[str, float] = {}

    for idx, sh in enumerate(shocks):
        t0 = time.perf_counter()
        alloc = solver.solve(sh)
        dt_ms = (time.perf_counter() - t0) * 1000.0
        latencies_ms[idx] = dt_ms

        prof = max(0.0, eval_shock_profit(sh, alloc))
        solver_profits[idx] = prof
        leg = float(legacy_profits[idx])
        opt = max(float(oracle_profits[idx]), prof)

        if opt > 1.0:
            capture_ratios.append(min(1.0, prof / opt))

        # Builder-rent auction outcome:
        # Legacy bot bids 85% of legacy_profit. To win, you must outbid legacy by $0.05
        # (and if solver_profit <= legacy_profit, you only win with prob 0.25 at 15% margin if tied!).
        legacy_bid = 0.85 * leg
        if prof > legacy_bid + 0.05:
            if prof >= leg:
                # Clear winner! You pay legacy_bid + $0.05 (or 85% if legacy == 0? No, if legacy == 0,
                # uncontested non-convex hook arb still pays small priority fee 10% + $0.05!)
                bid_paid = max(legacy_bid + 0.05, 0.12 * prof)
                raw_net = max(0.0, prof - bid_paid)
            else:
                # Beat legacy's bid, but legacy sees higher profit and can counter-bid -> lose auction!
                raw_net = 0.0
        else:
            raw_net = 0.0

        # Hard latency race survival probability: P_land = 1.0 if dt <= 1.0ms else exp(-1.5*(dt - 1.0))
        p_land = 1.0 if dt_ms <= 1.0 else math.exp(-1.5 * (dt_ms - 1.0))
        realized_net = raw_net * p_land
        net_auction_usd[idx] = realized_net

        daily_contrib = realized_net * sh.shocks_per_day_weight
        daily_net_usd += daily_contrib
        per_regime_daily[sh.regime] = per_regime_daily.get(sh.regime, 0.0) + daily_contrib

    return {
        "e2_net_daily_usd": float(daily_net_usd),
        "e2_opt_capture_pct": float(np.mean(capture_ratios) * 100.0) if capture_ratios else 0.0,
        "e2_p50_latency_ms": float(np.percentile(latencies_ms, 50)),
        "e2_p95_latency_ms": float(np.percentile(latencies_ms, 95)),
        "e2_mean_gross_usd": float(np.mean(solver_profits)),
        "e2_legacy_mean_gross_usd": float(np.mean(legacy_profits)),
        "e2_oracle_mean_gross_usd": float(np.mean(oracle_profits)),
        "e2_beat_legacy_pct": float(np.mean(solver_profits > legacy_profits + 0.5) * 100.0),
        "per_regime_daily_usd": per_regime_daily,
        "solver_profits": solver_profits,
        "legacy_profits": legacy_profits,
        "oracle_profits": oracle_profits,
        "latencies_ms": latencies_ms,
        "net_auction_usd": net_auction_usd,
    }
