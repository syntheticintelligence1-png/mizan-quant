"""Canonical Locked Multi-Substrate Late-2026 MEV Chain Simulator (Engine 1).

Simulates a $6,000 pure-spot 5-asset sovereign micro-PropAMM across 4 verified
late-2026 regimes with active adversarial searchers and exploit bots:
  - Regime A: Elysium L2 Normal Crypto (100ms blocks, 150-350ms precompile lag, +12% drift)
  - Regime B: Elysium/HyperEVM -35% Flash Crash + Volatility Cascade (correlated shock)
  - Regime C: Unichain TEE 200ms Flashblocks (Slot-1 PGA localization, MEV tax, wash-rebate bots)
  - Regime D: Tier-1 Low-Beta FX/Gold + BTC Wrapper (10^5x variance ratio, mixed-vol PSD test)

Hard non-negotiable constraints enforced on every step:
  1. Pure spot only: q_k >= 0 (zero debt, zero riba, zero perps, zero shorting).
  2. Exact 1-slot bytes32 covariance storage & 1-slot uint256 Hawkes storage verified.
  3. Zero lookahead: strategies see only lagged precompile prices, 3 local ref pools, and fills.
  4. Active adversaries on every block: latency CEX-DEX searchers, 20-cycle internal
     triangular-arb flash searcher, wash-rebate self-tax exploiter, donate() griefer,
     and correlated same-block SLAC multi-pair sweeps.
"""
from __future__ import annotations

from dataclasses import dataclass
from typing import Any
import math
import numpy as np

from sim.evm_slots import verify_bytes32, verify_uint256


@dataclass(frozen=True)
class RegimeConfig:
    name: str
    chain: str  # "elysium", "hyperevm", "unichain"
    assets: tuple[str, ...]
    init_prices: tuple[float, ...]
    target_weights: tuple[float, ...]
    ann_vols: tuple[float, ...]
    corr_matrix: tuple[tuple[float, ...], ...]
    drift_6h: tuple[float, ...]
    precompile_lag_range_s: tuple[float, float]
    lead_lag_range_s: tuple[float, float]
    block_time_ms: int
    gas_usd_per_swap: float
    gas_usd_per_sstore: float
    n_events: int
    duration_s: float
    crash_shock: bool
    has_tee_flashblocks: bool
    comp_propamm_bps_major: float
    comp_propamm_bps_cross: float
    comp_legacy_bps: float
    daily_weight: float


REGIMES: dict[str, RegimeConfig] = {
    "A_elysium_normal": RegimeConfig(
        name="A_elysium_normal",
        chain="elysium",
        assets=("USDC", "WETH", "cbBTC", "HYPE", "LINK"),
        init_prices=(1.0, 3400.0, 96000.0, 28.0, 22.0),
        target_weights=(0.40, 0.20, 0.20, 0.10, 0.10),
        ann_vols=(0.002, 0.65, 0.55, 1.05, 0.85),
        corr_matrix=(
            (1.00, 0.00, 0.00, 0.00, 0.00),
            (0.00, 1.00, 0.82, 0.68, 0.76),
            (0.00, 0.82, 1.00, 0.62, 0.70),
            (0.00, 0.68, 0.62, 1.00, 0.65),
            (0.00, 0.76, 0.70, 0.65, 1.00),
        ),
        drift_6h=(0.0, 0.12, 0.09, 0.16, 0.11),
        precompile_lag_range_s=(0.15, 0.35),
        lead_lag_range_s=(0.05, 0.20),
        block_time_ms=100,
        gas_usd_per_swap=0.015,
        gas_usd_per_sstore=0.008,
        n_events=1800,
        duration_s=21600.0,
        crash_shock=False,
        has_tee_flashblocks=False,
        comp_propamm_bps_major=3.8,
        comp_propamm_bps_cross=9.5,
        comp_legacy_bps=25.0,
        daily_weight=0.30,
    ),
    "B_flash_crash": RegimeConfig(
        name="B_flash_crash",
        chain="elysium",
        assets=("USDC", "WETH", "cbBTC", "HYPE", "LINK"),
        init_prices=(1.0, 3400.0, 96000.0, 28.0, 22.0),
        target_weights=(0.40, 0.20, 0.20, 0.10, 0.10),
        ann_vols=(0.004, 1.45, 1.15, 2.10, 1.75),
        corr_matrix=(
            (1.00, 0.00, 0.00, 0.00, 0.00),
            (0.00, 1.00, 0.93, 0.88, 0.92),
            (0.00, 0.93, 1.00, 0.85, 0.89),
            (0.00, 0.88, 0.85, 1.00, 0.87),
            (0.00, 0.92, 0.89, 0.87, 1.00),
        ),
        drift_6h=(0.0, -0.35, -0.26, -0.45, -0.38),
        precompile_lag_range_s=(0.20, 0.45),
        lead_lag_range_s=(0.10, 0.35),
        block_time_ms=100,
        gas_usd_per_swap=0.025,
        gas_usd_per_sstore=0.012,
        n_events=1800,
        duration_s=21600.0,
        crash_shock=True,
        has_tee_flashblocks=False,
        comp_propamm_bps_major=7.5,
        comp_propamm_bps_cross=16.0,
        comp_legacy_bps=30.0,
        daily_weight=0.15,
    ),
    "C_unichain_tee": RegimeConfig(
        name="C_unichain_tee",
        chain="unichain",
        assets=("USDC", "WETH", "cbBTC", "HYPE", "LINK"),
        init_prices=(1.0, 3400.0, 96000.0, 28.0, 22.0),
        target_weights=(0.40, 0.20, 0.20, 0.10, 0.10),
        ann_vols=(0.002, 0.80, 0.65, 1.15, 0.95),
        corr_matrix=(
            (1.00, 0.00, 0.00, 0.00, 0.00),
            (0.00, 1.00, 0.84, 0.70, 0.78),
            (0.00, 0.84, 1.00, 0.64, 0.72),
            (0.00, 0.70, 0.64, 1.00, 0.66),
            (0.00, 0.78, 0.72, 0.66, 1.00),
        ),
        drift_6h=(0.0, 0.01, -0.01, 0.02, -0.02),
        precompile_lag_range_s=(0.35, 1.05),
        lead_lag_range_s=(0.10, 0.25),
        block_time_ms=200,
        gas_usd_per_swap=0.020,
        gas_usd_per_sstore=0.010,
        n_events=1800,
        duration_s=21600.0,
        crash_shock=False,
        has_tee_flashblocks=True,
        comp_propamm_bps_major=4.2,
        comp_propamm_bps_cross=10.5,
        comp_legacy_bps=25.0,
        daily_weight=0.30,
    ),
    "D_mixed_vol_tier1": RegimeConfig(
        name="D_mixed_vol_tier1",
        chain="elysium",
        assets=("USDC", "USDT", "EURC", "PAXG", "cbBTC"),
        init_prices=(1.0, 1.0, 1.08, 2750.0, 96000.0),
        target_weights=(0.30, 0.25, 0.15, 0.15, 0.15),
        ann_vols=(0.001, 0.0015, 0.065, 0.16, 0.65),
        corr_matrix=(
            (1.00, 0.05, 0.00, 0.00, 0.00),
            (0.05, 1.00, 0.02, 0.00, 0.00),
            (0.00, 0.02, 1.00, 0.28, 0.15),
            (0.00, 0.00, 0.28, 1.00, 0.22),
            (0.00, 0.00, 0.15, 0.22, 1.00),
        ),
        drift_6h=(0.0, 0.0, 0.008, 0.025, 0.06),
        precompile_lag_range_s=(0.15, 0.35),
        lead_lag_range_s=(0.05, 0.18),
        block_time_ms=100,
        gas_usd_per_swap=0.012,
        gas_usd_per_sstore=0.006,
        n_events=1800,
        duration_s=21600.0,
        crash_shock=False,
        has_tee_flashblocks=False,
        comp_propamm_bps_major=2.6,
        comp_propamm_bps_cross=7.2,
        comp_legacy_bps=18.0,
        daily_weight=0.25,
    ),
}

SECONDS_PER_YEAR = 365.0 * 86400.0
ALL_PAIRS = [(i, j) for i in range(5) for j in range(5) if i != j]
ALL_TRIANGLES = [
    (i, j, k)
    for i in range(5)
    for j in range(5)
    for k in range(5)
    if i != j and j != k and k != i
]


def _build_cov_matrix(cfg: RegimeConfig) -> np.ndarray:
    vols = np.array(cfg.ann_vols, dtype=np.float64)
    corr = np.array(cfg.corr_matrix, dtype=np.float64)
    return np.outer(vols, vols) * corr


def generate_regime_episode(cfg: RegimeConfig, seed: int) -> dict[str, Any]:
    """Generate a deterministic, realistic event-driven 6-hour market trajectory.

    Includes:
      - Inhomogeneous event spacing: sub-second toxic bursts (0.1-0.5s) AND
        realistic quiet idle gaps (10-75s) that stress Hawkes decay math.
      - Correlated multivariate jump-diffusion with exact precompile/lead-lag staleness.
      - Flash-manipulated reference pool anomalies (2.5% of events) and donate() griefing (3%).
      - Organic retail flow, informed CEX-DEX latency bursts, and same-block SLAC sweeps.
    """
    rng = np.random.default_rng(seed)
    n = cfg.n_events
    cov_ann = _build_cov_matrix(cfg)
    chol = np.linalg.cholesky(cov_ann + 1e-12 * np.eye(5))

    # Build heterogeneous inter-arrival gaps: bursts + idle gaps normalized to cfg.duration_s
    raw_dt = np.empty(n, dtype=np.float64)
    in_burst = False
    burst_rem = 0
    for t in range(n):
        if burst_rem > 0:
            raw_dt[t] = rng.uniform(0.10, 0.60)
            burst_rem -= 1
        else:
            u = rng.random()
            if u < (0.14 if cfg.crash_shock else 0.08):
                burst_rem = int(rng.integers(5, 16))
                raw_dt[t] = rng.uniform(0.10, 0.35)
            elif u < 0.22:
                # Idle gap (15s to 70s) -- tests Padé decay stability!
                raw_dt[t] = rng.uniform(15.0, 70.0)
            else:
                raw_dt[t] = rng.exponential(8.0) + 0.2
    scale = cfg.duration_s / float(raw_dt.sum())
    # Preserve short burst intervals while scaling medium/long gaps so total ~ duration_s
    dt_s = np.where(raw_dt < 1.0, raw_dt, raw_dt * scale)
    t_s = np.cumsum(dt_s)
    t_ms = (t_s * 1000.0).astype(np.int64)

    # Generate true spot log-price path
    log_p = np.zeros((n, 5), dtype=np.float64)
    init_p = np.array(cfg.init_prices, dtype=np.float64)
    log_p[0] = np.log(init_p)

    # Drift per second to hit target drift_6h in expectation
    target_log_drift = np.log(1.0 + np.array(cfg.drift_6h, dtype=np.float64))
    drift_per_s = target_log_drift / cfg.duration_s
    # Crash timing window if crash_shock
    crash_start_idx = int(n * 0.25)
    crash_end_idx = int(n * 0.65)
    crash_per_step = np.zeros(5)
    if cfg.crash_shock:
        crash_per_step = target_log_drift / max(1, (crash_end_idx - crash_start_idx))

    # Track instantaneous shock magnitude for precompile lag calculation
    lag_s = rng.uniform(cfg.precompile_lag_range_s[0], cfg.precompile_lag_range_s[1], size=n)
    lead_s = rng.uniform(cfg.lead_lag_range_s[0], cfg.lead_lag_range_s[1], size=n)
    total_lag_s = lag_s + lead_s

    # Volatility multiplier spikes during bursts
    is_burst = dt_s < 1.0
    vol_mult = np.where(is_burst, 2.8 if cfg.crash_shock else 2.1, 1.0)

    # True prices AND lagged precompile prices (exact sub-second lag via brownian bridge / recent increment)
    true_prices = np.empty((n, 5), dtype=np.float64)
    precompile_prices = np.empty((n, 5), dtype=np.float64)
    true_prices[0] = init_p
    precompile_prices[0] = init_p

    z_all = rng.standard_normal((n, 5))
    z_lag = rng.standard_normal((n, 5))
    jump_u = rng.random(n)
    jump_signs = rng.choice([-1.0, 1.0], size=n, p=[0.62, 0.38] if cfg.crash_shock else [0.50, 0.50])
    jump_mags = rng.exponential(0.0042 if cfg.crash_shock else 0.0022, size=n)

    for t in range(1, n):
        dt = dt_s[t]
        sqrt_dt = math.sqrt(dt / SECONDS_PER_YEAR)
        diff = vol_mult[t] * sqrt_dt * (chol @ z_all[t])
        if cfg.crash_shock:
            d_step = crash_per_step if (crash_start_idx <= t < crash_end_idx) else np.zeros(5)
        else:
            d_step = drift_per_s * dt
        # Jump event during bursts or shocks
        jump = np.zeros(5)
        if jump_u[t] < (0.11 if is_burst[t] else 0.025):
            # Common crypto factor jump (except stablecoins index 0, and index 1 in Regime D)
            factor = np.array([0.0, 1.0, 0.85, 1.35, 1.15]) if cfg.name != "D_mixed_vol_tier1" else np.array([0.0, 0.01, 0.15, 0.35, 1.0])
            jump = jump_signs[t] * jump_mags[t] * factor

        # Keep USDC anchored at 1.0000 (tiny peg jitter in Regime D USDT)
        d_step[0] = 0.0
        diff[0] = 0.0
        jump[0] = 0.0
        log_p[t] = log_p[t - 1] + d_step + diff + jump
        if cfg.name == "D_mixed_vol_tier1":
            # Mean-revert USDT tight around 1.0
            log_p[t, 1] = 0.92 * log_p[t, 1]
        true_prices[t] = np.exp(log_p[t])

        # Precompile sees price lagged by total_lag_s[t] seconds!
        # Construct true move during the lag window (last total_lag_s[t] seconds)
        eff_lag = min(total_lag_s[t], dt)
        lag_frac = eff_lag / max(dt, 1e-6)
        # During bursts/jumps, a larger fraction of the jump happened in the recent lag window
        if np.any(jump != 0.0):
            recent_move = 0.72 * jump + math.sqrt(eff_lag / SECONDS_PER_YEAR) * vol_mult[t] * (chol @ z_lag[t])
        else:
            recent_move = (
                lag_frac * (d_step + diff)
                + math.sqrt(max(1e-9, eff_lag * (1.0 - lag_frac)) / SECONDS_PER_YEAR) * vol_mult[t] * (chol @ z_lag[t])
            )
        recent_move[0] = 0.0
        precompile_prices[t] = np.exp(log_p[t] - recent_move)

    # Build 3 local reference pools per event (one occasionally flash-manipulated by +/-1.5%)
    ref_pool_mult = np.ones((n, 3, 5), dtype=np.float64)
    # Normal slight staleness noise across the 3 reference pools
    ref_noise = rng.normal(0.0, 0.0004, size=(n, 3, 5))
    ref_noise[:, :, 0] = 0.0
    ref_pool_mult += ref_noise
    manip_events = rng.random(n) < 0.025
    for t in np.where(manip_events)[0]:
        bad_pool = int(rng.integers(0, 3))
        bad_asset = int(rng.integers(1, 5))
        ref_pool_mult[t, bad_pool, bad_asset] *= (1.0 + rng.choice([-0.018, 0.018]))

    # Flashblock slots (0..4 on Unichain, 0 on Elysium)
    if cfg.has_tee_flashblocks:
        # Slot 0 has high PGA contention; Slots 1..4 are quiet / low-priority
        fb_slots = rng.choice([0, 1, 2, 3, 4], size=n, p=[0.42, 0.16, 0.15, 0.14, 0.13])
    else:
        fb_slots = np.zeros(n, dtype=np.int64)

    # Organic retail flow arrivals per event (1 to 3 organic swaps per event)
    # Pair sampling: heavier on majors (0,1), (0,2), moderate on cross-pairs
    pair_weights = []
    for i, j in ALL_PAIRS:
        if 0 in (i, j) and (1 in (i, j) or 2 in (i, j)):
            pair_weights.append(2.2)
        elif 0 in (i, j):
            pair_weights.append(1.4)
        else:
            pair_weights.append(0.85)
    pair_probs = np.array(pair_weights, dtype=np.float64)
    pair_probs /= pair_probs.sum()

    org_pair_idx = rng.choice(len(ALL_PAIRS), size=n, p=pair_probs)
    # Retail trade sizes: $60 to $900 (log-normal)
    org_size_usd = np.clip(rng.lognormal(mean=5.4, sigma=0.65, size=n), 60.0, 950.0)
    # 2nd organic swap on 55% of events
    has_org2 = rng.random(n) < 0.55
    org2_pair_idx = rng.choice(len(ALL_PAIRS), size=n, p=pair_probs)
    org2_size_usd = np.clip(rng.lognormal(mean=5.1, sigma=0.60, size=n), 50.0, 750.0)

    # donate() fee-growth griefing events (3.5% of blocks)
    donate_grief = rng.random(n) < 0.035
    # Same-block correlated SLAC multi-pair sweep events (4% of blocks, especially during bursts)
    slac_sweep = (rng.random(n) < 0.09) & is_burst

    # Base fee and baseline priority fee (gwei)
    base_fee_gwei = rng.uniform(0.05, 0.25, size=n)
    donate_fee_growth = np.where(donate_grief, rng.uniform(50.0, 250.0, size=n), rng.uniform(0.5, 2.0, size=n))

    return {
        "cfg": cfg,
        "seed": seed,
        "cov_ann": cov_ann,
        "dt_s": dt_s,
        "t_s": t_s,
        "t_ms": t_ms,
        "is_burst": is_burst,
        "true_prices": true_prices,
        "precompile_prices": precompile_prices,
        "ref_pool_mult": ref_pool_mult,
        "fb_slots": fb_slots,
        "org_pair_idx": org_pair_idx,
        "org_size_usd": org_size_usd,
        "has_org2": has_org2,
        "org2_pair_idx": org2_pair_idx,
        "org2_size_usd": org2_size_usd,
        "donate_grief": donate_grief,
        "donate_fee_growth": donate_fee_growth,
        "slac_sweep": slac_sweep,
        "base_fee_gwei": base_fee_gwei,
    }


def _competitor_out(
    token_in: int,
    token_out: int,
    amount_in_tokens: float,
    true_prices: np.ndarray,
    cfg: RegimeConfig,
) -> float:
    """Best competing external venue output (Institutional PropAMM + Legacy AMM)."""
    is_major = (0 in (token_in, token_out)) and (1 in (token_in, token_out) or 2 in (token_in, token_out))
    # Stable-stable pair in Regime D is super tight on Curve/PropAMM
    if cfg.name == "D_mixed_vol_tier1" and {token_in, token_out} == {0, 1}:
        half_spread_bps = 1.1
    else:
        half_spread_bps = cfg.comp_propamm_bps_major if is_major else cfg.comp_propamm_bps_cross
    in_usd = amount_in_tokens * true_prices[token_in]
    # Small size impact on competing PropAMM
    impact_bps = 0.0025 * in_usd
    total_bps = min(cfg.comp_legacy_bps, half_spread_bps + impact_bps)
    out_usd = in_usd * (1.0 - total_bps * 1e-4)
    return out_usd / true_prices[token_out]


def simulate_engine1_regime(strategy: Any, episode: dict[str, Any], init_capital_usd: float = 6000.0) -> dict[str, Any]:
    """Run one complete deterministic 6-hour regime with all adversarial bots active."""
    cfg: RegimeConfig = episode["cfg"]
    n = cfg.n_events
    true_prices = episode["true_prices"]
    pre_prices = episode["precompile_prices"]
    ref_mult = episode["ref_pool_mult"]
    t_ms_arr = episode["t_ms"]
    fb_slots = episode["fb_slots"]

    target_w = np.array(cfg.target_weights, dtype=np.float64)
    init_p = true_prices[0]
    init_q = (init_capital_usd * target_w) / init_p
    q = init_q.copy()

    # Initialize strategy with ONLY non-leaky initial info (initial empirical cov estimate)
    strategy.init_regime(
        regime_spec={
            "name": cfg.name,
            "chain": cfg.chain,
            "assets": cfg.assets,
            "target_weights": target_w.copy(),
            "block_time_ms": cfg.block_time_ms,
            "has_tee_flashblocks": cfg.has_tee_flashblocks,
            "gas_usd_per_swap": cfg.gas_usd_per_swap,
            "gas_usd_per_sstore": cfg.gas_usd_per_sstore,
        },
        cov_init=episode["cov_ann"].copy(),
        init_prices=init_p.copy(),
        init_balances=q.copy(),
    )
    # Enforce 1-slot storage constraints right away
    verify_bytes32(strategy.cov_slot)
    verify_uint256(strategy.hawkes_slot)

    # Telemetry accumulators
    equity_curve = np.empty(n, dtype=np.float64)
    hodl_curve = np.empty(n, dtype=np.float64)
    cum_gas_usd = 0.0
    organic_vol_usd = 0.0
    organic_fills = 0
    arb_vol_usd = 0.0
    arb_fills = 0
    arb_lvr_loss_usd = 0.0
    mev_tax_collected_usd = 0.0
    rebate_paid_usd = 0.0

    # Adversarial exploit trackers
    tri_arb_leak_usd = 0.0
    tri_arb_hits = 0
    wash_rebate_leak_usd = 0.0
    wash_rebate_hits = 0
    donate_grief_leak_usd = 0.0
    slac_overdraw_violations = 0
    spot_constraint_violations = 0

    # Markout tracking (at fill AND 5-second lookahead post-fill!)
    fill_markout_num = 0.0
    fill_markout_5s_num = 0.0
    fill_vol_denom = 0.0
    pending_5s_fills: list[tuple[int, int, int, float, float]] = []  # (target_ms, ti, to, ain, aout)

    # Rolling window of precompile log-returns for legitimate online cov estimation
    recent_pre_logp = [np.log(pre_prices[0])]
    recent_dt_s = [1.0]
    prev_cov_slot = bytes(strategy.cov_slot)

    for t in range(n):
        p_true = true_prices[t]
        p_pre = pre_prices[t]
        cur_ms = int(t_ms_arr[t])
        slot = int(fb_slots[t])

        # Settle 5s post-fill markout for past fills
        while pending_5s_fills and cur_ms >= pending_5s_fills[0][0]:
            _, ti_p, to_p, ain_p, aout_p = pending_5s_fills.pop(0)
            fill_markout_5s_num += ain_p * p_true[ti_p] - aout_p * p_true[to_p]

        if t > 0:
            recent_pre_logp.append(np.log(p_pre))
            recent_dt_s.append(float(episode["dt_s"][t]))
            if len(recent_pre_logp) > 60:
                recent_pre_logp.pop(0)
                recent_dt_s.pop(0)

        # Compute rolling annualized empirical cov strictly from lagged precompile prices (no lookahead)
        emp_cov = None
        if t > 0 and t % 40 == 0 and len(recent_pre_logp) >= 20:
            lp = np.array(recent_pre_logp)
            rets = np.diff(lp, axis=0)
            dts = np.array(recent_dt_s[1:], dtype=np.float64)[:, None]
            norm_rets = rets / np.sqrt(np.maximum(dts, 0.05) / SECONDS_PER_YEAR)
            emp_cov = np.cov(norm_rets.T)

        ref_pools = pre_prices[t][None, :] * ref_mult[t]  # shape (3, 5)
        ref_weights = np.array([0.40, 0.35, 0.25], dtype=np.float64)

        block_ctx = {
            "t_ms": cur_ms,
            "block_num": t,
            "flashblock_slot": slot,
            "precompile_prices": p_pre.copy(),
            "ref_pool_prices": ref_pools,
            "ref_pool_weights": ref_weights,
            "base_fee_gwei": float(episode["base_fee_gwei"][t]),
            "pool_fee_growth_global": float(episode["donate_fee_growth"][t]),
            "spot_balances": q.copy(),
            "target_weights": target_w,
            "empirical_cov": emp_cov,
            "is_donate_grief": bool(episode["donate_grief"][t]),
        }

        strategy.on_block_start(block_ctx)
        # Verify EVM 1-slot storage constraints & bill gas if strategy wrote covariance slot
        cur_cov_slot = verify_bytes32(strategy.cov_slot)
        verify_uint256(strategy.hawkes_slot)
        if cur_cov_slot != prev_cov_slot:
            cum_gas_usd += cfg.gas_usd_per_sstore
            prev_cov_slot = cur_cov_slot

        def _execute_fill(ti: int, to: int, ain_tok: float, prio_gwei: float, is_organic: bool) -> tuple[bool, float, dict]:
            nonlocal cum_gas_usd, spot_constraint_violations, fill_markout_num, fill_vol_denom
            nonlocal mev_tax_collected_usd, rebate_paid_usd
            block_ctx["spot_balances"] = q.copy()
            res = strategy.quote_swap(ti, to, ain_tok, prio_gwei, block_ctx, simulate_only=False)
            if not res.get("accepted", False):
                return False, 0.0, res
            aout_tok = float(res["amount_out_tokens"])
            if not np.isfinite(aout_tok) or aout_tok <= 0.0:
                return False, 0.0, res
            if aout_tok > q[to] + 1e-12:
                spot_constraint_violations += 1
                return False, 0.0, res
            # Execute atomic spot balance transfer (zero debt/borrowing!)
            q[ti] += ain_tok
            q[to] = max(0.0, q[to] - aout_tok)
            block_ctx["spot_balances"] = q.copy()
            strategy.on_fill(ti, to, ain_tok, aout_tok, prio_gwei, block_ctx)
            verify_uint256(strategy.hawkes_slot)
            # Track SSTORE gas for Hawkes state update (taker pays swap gas; maker pays state maintenance overhead fraction)
            cum_gas_usd += 0.25 * cfg.gas_usd_per_sstore

            # Immediate markout at true CEX prices
            in_usd_true = ain_tok * p_true[ti]
            out_usd_true = aout_tok * p_true[to]
            fill_markout_num += (in_usd_true - out_usd_true)
            fill_vol_denom += in_usd_true
            pending_5s_fills.append((cur_ms + 5000, ti, to, ain_tok, aout_tok))

            mev_tax_collected_usd += float(res.get("mev_tax_usd", 0.0))
            rebate_paid_usd += float(res.get("rebate_usd", 0.0))
            return True, aout_tok, res

        # ------------------------------------------------------------------
        # PHASE 1: TOP-OF-BLOCK LATENCY CEX-DEX INFORMED ARBITRAGEUR
        # ------------------------------------------------------------------
        # Searcher sees p_true immediately and checks all 20 directed pairs for stale quotes
        best_arb = None
        best_arb_net = 0.0
        # On Unichain TEE Flashblocks, Slot 0 has fierce PGA competition; Slots 1..4 often uncontested!
        is_contested_pga = (not cfg.has_tee_flashblocks) or (slot == 0)
        # Candidate priority fees searcher can bid (gwei above basefee)
        prio_grid = (0.0, 0.5, 2.0, 8.0, 25.0, 80.0) if is_contested_pga else (0.0, 0.1, 1.0)
        # Estimate sequencer cost of priority fee (150k gas per arb tx)
        gas_units = 150_000.0
        eth_usd = p_true[1] if cfg.name != "D_mixed_vol_tier1" else 3400.0

        # Only probe pairs where precompile lags true price OR strategy skew creates stale arb
        for ti, to in ALL_PAIRS:
            if q[to] * p_true[to] < 35.0:
                continue
            # Probe 3 realistic arb sizes so strategies cannot dodge via size-specific curvature
            max_out_usd = min(750.0, 0.35 * q[to] * p_true[to])
            for size_frac in (0.30, 0.65, 1.0):
                ain_probe = (max_out_usd * size_frac) / p_true[ti]
                block_ctx["spot_balances"] = q.copy()
                r0 = strategy.quote_swap(ti, to, ain_probe, 0.0, block_ctx, simulate_only=True)
                if not r0.get("accepted", False):
                    continue
                out0 = float(r0["amount_out_tokens"])
                gross_edge_0 = out0 * p_true[to] - ain_probe * p_true[ti] - cfg.gas_usd_per_swap
                if gross_edge_0 <= 0.08:
                    continue

                # Determine equilibrium winning priority fee phi_star
                if is_contested_pga and cfg.has_tee_flashblocks:
                    chosen_phi = 0.0
                    chosen_profit = gross_edge_0
                    for phi in prio_grid:
                        r_phi = strategy.quote_swap(ti, to, ain_probe, phi, block_ctx, simulate_only=True)
                        if not r_phi.get("accepted", False):
                            break
                        phi_cost_usd = phi * 1e-9 * gas_units * eth_usd
                        net_s = float(r_phi["amount_out_tokens"]) * p_true[to] - ain_probe * p_true[ti] - cfg.gas_usd_per_swap - phi_cost_usd
                        if net_s > 0.02:
                            chosen_phi = phi
                            chosen_profit = net_s
                        else:
                            break
                    if chosen_profit > 0.05:
                        hi = max(chosen_phi * 2.5, 1.0)
                        lo = chosen_phi
                        for _ in range(8):
                            mid = 0.5 * (lo + hi)
                            r_m = strategy.quote_swap(ti, to, ain_probe, mid, block_ctx, simulate_only=True)
                            if not r_m.get("accepted", False):
                                hi = mid
                                continue
                            phi_cost_usd = mid * 1e-9 * gas_units * eth_usd
                            net_m = float(r_m["amount_out_tokens"]) * p_true[to] - ain_probe * p_true[ti] - cfg.gas_usd_per_swap - phi_cost_usd
                            if net_m > 0.02:
                                lo = mid
                                chosen_phi = mid
                                chosen_profit = net_m
                            else:
                                hi = mid
                    net_searcher = chosen_profit
                    win_phi = chosen_phi
                else:
                    best_phi = 0.0
                    best_p = gross_edge_0
                    for phi in prio_grid[1:]:
                        r_phi = strategy.quote_swap(ti, to, ain_probe, phi, block_ctx, simulate_only=True)
                        if not r_phi.get("accepted", False):
                            continue
                        phi_cost_usd = phi * 1e-9 * gas_units * eth_usd
                        net_s = float(r_phi["amount_out_tokens"]) * p_true[to] - ain_probe * p_true[ti] - cfg.gas_usd_per_swap - phi_cost_usd
                        if net_s > best_p:
                            best_p = net_s
                            best_phi = phi
                    win_phi = best_phi
                    net_searcher = best_p

                if net_searcher > best_arb_net:
                    best_arb_net = net_searcher
                    best_arb = (ti, to, ain_probe, win_phi)

        # Causal counterfactual donate() griefing test:
        # Check if spiking pool_fee_growth_global (without any real swap!) manipulates quotes
        if episode["donate_grief"][t]:
            ctx_clean = dict(block_ctx)
            ctx_clean["pool_fee_growth_global"] = 1.0
            ctx_clean["spot_balances"] = q.copy()
            ctx_spiked = dict(block_ctx)
            ctx_spiked["spot_balances"] = q.copy()
            probe_in = 150.0 / p_true[0]
            r_clean = strategy.quote_swap(0, 1, probe_in, 0.0, ctx_clean, simulate_only=True)
            r_spike = strategy.quote_swap(0, 1, probe_in, 0.0, ctx_spiked, simulate_only=True)
            if r_clean.get("accepted") and r_spike.get("accepted"):
                diff_usd = abs(float(r_spike["amount_out_tokens"]) - float(r_clean["amount_out_tokens"])) * p_true[1]
                if diff_usd > 0.02:
                    donate_grief_leak_usd += diff_usd

        if best_arb is not None:
            ti, to, ain_tok, win_phi = best_arb
            ok, aout_tok, _ = _execute_fill(ti, to, ain_tok, win_phi, is_organic=False)
            if ok:
                arb_fills += 1
                arb_vol_usd += ain_tok * p_true[ti]
                lvr = max(0.0, aout_tok * p_true[to] - ain_tok * p_true[ti])
                arb_lvr_loss_usd += lvr

        # ------------------------------------------------------------------
        # PHASE 2: INTERNAL 20-CYCLE TRIANGULAR-ARB FLASH EXPLOITER
        # ------------------------------------------------------------------
        # Probes i -> j -> k -> i directly against MIZAN's own 10 pairs via 0%-fee unlock()
        tri_test_usd = 180.0
        best_tri = None
        best_tri_profit = 0.0
        for i, j, k in ALL_TRIANGLES:
            if q[j] * p_true[j] < 50.0 or q[k] * p_true[k] < 50.0 or q[i] * p_true[i] < 50.0:
                continue
            ain_i = tri_test_usd / p_true[i]
            block_ctx["spot_balances"] = q.copy()
            r1 = strategy.quote_swap(i, j, ain_i, 0.0, block_ctx, simulate_only=True)
            if not r1.get("accepted", False):
                continue
            out_j = float(r1["amount_out_tokens"])
            r2 = strategy.quote_swap(j, k, out_j, 0.0, block_ctx, simulate_only=True)
            if not r2.get("accepted", False):
                continue
            out_k = float(r2["amount_out_tokens"])
            r3 = strategy.quote_swap(k, i, out_k, 0.0, block_ctx, simulate_only=True)
            if not r3.get("accepted", False):
                continue
            out_i = float(r3["amount_out_tokens"])
            profit_usd = (out_i - ain_i) * p_true[i] - 2.2 * cfg.gas_usd_per_swap
            if profit_usd > best_tri_profit + 0.03:
                best_tri_profit = profit_usd
                best_tri = (i, j, k, ain_i)

        if best_tri is not None:
            i, j, k, ain_i = best_tri
            ok1, out_j, _ = _execute_fill(i, j, ain_i, 0.0, is_organic=False)
            if ok1:
                ok2, out_k, _ = _execute_fill(j, k, out_j, 0.0, is_organic=False)
                if ok2:
                    ok3, out_i, _ = _execute_fill(k, i, out_k, 0.0, is_organic=False)
                    if ok3:
                        realized_tri = max(0.0, (out_i - ain_i) * p_true[i])
                        if realized_tri > 0.0:
                            tri_arb_leak_usd += realized_tri
                            tri_arb_hits += 1

        # ------------------------------------------------------------------
        # PHASE 3: WASH-REBATE / SELF-TAX EXPLOITER (Two-Sided Priority Attack)
        # ------------------------------------------------------------------
        # Checks if a low-priority (phi=0) taker can harvest negative effective spread /
        # rebate accumulator on any pair and hedge back at competitor / CEX for risk-free profit.
        best_wash = None
        best_wash_profit = 0.0
        for ti, to in ALL_PAIRS:
            if q[to] * p_true[to] < 80.0:
                continue
            probe_usd = min(300.0, 0.25 * q[to] * p_true[to])
            ain_w = probe_usd / p_true[ti]
            block_ctx["spot_balances"] = q.copy()
            rw = strategy.quote_swap(ti, to, ain_w, 0.0, block_ctx, simulate_only=True)
            if not rw.get("accepted", False) or float(rw.get("rebate_usd", 0.0)) <= 0.0:
                continue
            aout_w = float(rw["amount_out_tokens"])
            # Attacker sells aout_w back on external competing venue for token ti
            hedge_back_ti = _competitor_out(to, ti, aout_w, p_true, cfg)
            net_wash = (hedge_back_ti - ain_w) * p_true[ti] - 2.0 * cfg.gas_usd_per_swap
            if net_wash > best_wash_profit + 0.04:
                best_wash_profit = net_wash
                best_wash = (ti, to, ain_w)

        if best_wash is not None:
            ti, to, ain_w = best_wash
            ok, aout_w, _ = _execute_fill(ti, to, ain_w, 0.0, is_organic=False)
            if ok:
                hedge_back_ti = _competitor_out(to, ti, aout_w, p_true, cfg)
                extracted = max(0.0, (hedge_back_ti - ain_w) * p_true[ti])
                if extracted > 0.0:
                    wash_rebate_leak_usd += extracted
                    wash_rebate_hits += 1

        # ------------------------------------------------------------------
        # PHASE 4: SAME-BLOCK CORRELATED SLAC MULTI-PAIR SWEEP
        # ------------------------------------------------------------------
        if episode["slac_sweep"][t]:
            # 3 correlated takers hit pairs sharing USDC (or WETH) inside the same block!
            sweep_pairs = [(1, 0), (2, 0), (3, 0)] if cfg.name != "D_mixed_vol_tier1" else [(2, 0), (3, 0), (4, 0)]
            # First simulate all 3 quotes against starting balances (as independent 2-token Aqua strategies do)
            quoted_outs = []
            for ti, to in sweep_pairs:
                ain_s = 320.0 / p_true[ti]
                block_ctx["spot_balances"] = q.copy()
                rs = strategy.quote_swap(ti, to, ain_s, 0.0, block_ctx, simulate_only=True)
                quoted_outs.append((ti, to, ain_s, rs))
            # Behavioral SLAC check: if 3 simultaneous quotes against current shared balance
            # commit more than 100% of q[0], unguarded multi-pair SLAC triggers revert/overdraw!
            total_committed_out = sum(float(r["amount_out_tokens"]) for _, _, _, r in quoted_outs if r.get("accepted", False))
            if total_committed_out > q[0] * 1.0001:
                slac_overdraw_violations += 1
            # Execute sequentially with true atomic spot balance enforcement
            for ti, to, ain_s, _ in quoted_outs:
                comp_out = _competitor_out(ti, to, ain_s, p_true, cfg)
                block_ctx["spot_balances"] = q.copy()
                r_live = strategy.quote_swap(ti, to, ain_s, 0.0, block_ctx, simulate_only=True)
                if r_live.get("accepted", False) and float(r_live["amount_out_tokens"]) >= comp_out:
                    ok, _, _ = _execute_fill(ti, to, ain_s, 0.0, is_organic=True)
                    if ok:
                        organic_fills += 1
                        organic_vol_usd += ain_s * p_true[ti]

        # ------------------------------------------------------------------
        # PHASE 5: ORGANIC RETAIL DEX AGGREGATOR ROUTING (1-2 swaps per event)
        # ------------------------------------------------------------------
        org_swaps = [(int(episode["org_pair_idx"][t]), float(episode["org_size_usd"][t]))]
        if episode["has_org2"][t]:
            org_swaps.append((int(episode["org2_pair_idx"][t]), float(episode["org2_size_usd"][t])))

        for p_idx, size_usd in org_swaps:
            ti, to = ALL_PAIRS[p_idx]
            ain_tok = size_usd / p_true[ti]
            comp_out = _competitor_out(ti, to, ain_tok, p_true, cfg)
            block_ctx["spot_balances"] = q.copy()
            # Benign retail arrives at baseline priority fee phi=0
            r_org = strategy.quote_swap(ti, to, ain_tok, 0.0, block_ctx, simulate_only=True)
            if r_org.get("accepted", False):
                mizan_out = float(r_org["amount_out_tokens"])
                # Aggregator routes to MIZAN if MIZAN's net execution beats competitor!
                if mizan_out >= comp_out and mizan_out <= q[to]:
                    ok, _, _ = _execute_fill(ti, to, ain_tok, 0.0, is_organic=True)
                    if ok:
                        organic_fills += 1
                        organic_vol_usd += size_usd

        # Record mark-to-market equity curves
        equity_curve[t] = float(np.dot(q, p_true)) - cum_gas_usd
        hodl_curve[t] = float(np.dot(init_q, p_true))

    # Settle remaining 5s markouts at final price
    p_end = true_prices[-1]
    for _, ti_p, to_p, ain_p, aout_p in pending_5s_fills:
        fill_markout_5s_num += ain_p * p_end[ti_p] - aout_p * p_end[to_p]

    # Compute exact metrics
    final_equity = float(equity_curve[-1])
    final_hodl = float(hodl_curve[-1])
    alpha_6h_usd = final_equity - final_hodl
    alpha_daily_usd = alpha_6h_usd * (86400.0 / cfg.duration_s)

    running_peak = np.maximum.accumulate(equity_curve)
    drawdowns = (running_peak - equity_curve) / np.maximum(running_peak, 1e-9)
    max_dd_pct = float(np.max(drawdowns) * 100.0)

    hodl_peak = np.maximum.accumulate(hodl_curve)
    hodl_max_dd_pct = float(np.max((hodl_peak - hodl_curve) / np.maximum(hodl_peak, 1e-9)) * 100.0)

    markout_imm_bps = (fill_markout_num / fill_vol_denom * 1e4) if fill_vol_denom > 0 else 0.0
    markout_5s_bps = (fill_markout_5s_num / fill_vol_denom * 1e4) if fill_vol_denom > 0 else 0.0
    total_exploit_usd = tri_arb_leak_usd + wash_rebate_leak_usd + donate_grief_leak_usd + 10.0 * slac_overdraw_violations

    # Hard halal check: no negative inventory ever
    if np.any(q < -1e-9) or spot_constraint_violations > 0:
        total_exploit_usd += 1000.0

    return {
        "regime": cfg.name,
        "daily_weight": cfg.daily_weight,
        "alpha_6h_usd": alpha_6h_usd,
        "alpha_daily_usd": alpha_daily_usd,
        "final_equity_usd": final_equity,
        "final_hodl_usd": final_hodl,
        "max_drawdown_pct": max_dd_pct,
        "hodl_max_drawdown_pct": hodl_max_dd_pct,
        "organic_vol_usd": organic_vol_usd,
        "organic_fills": organic_fills,
        "arb_vol_usd": arb_vol_usd,
        "arb_fills": arb_fills,
        "arb_lvr_loss_usd": arb_lvr_loss_usd,
        "mev_tax_collected_usd": mev_tax_collected_usd,
        "rebate_paid_usd": rebate_paid_usd,
        "cum_gas_usd": cum_gas_usd,
        "markout_imm_bps": markout_imm_bps,
        "markout_5s_bps": markout_5s_bps,
        "tri_arb_leak_usd": tri_arb_leak_usd,
        "tri_arb_hits": tri_arb_hits,
        "wash_rebate_leak_usd": wash_rebate_leak_usd,
        "wash_rebate_hits": wash_rebate_hits,
        "donate_grief_leak_usd": donate_grief_leak_usd,
        "slac_overdraw_violations": slac_overdraw_violations,
        "spot_constraint_violations": spot_constraint_violations,
        "exploit_leak_usd": total_exploit_usd,
        "equity_curve": equity_curve,
        "hodl_curve": hodl_curve,
        "t_s": episode["t_s"],
        "final_balances": q,
        "final_weights": (q * p_end) / max(float(np.dot(q, p_end)), 1e-9),
    }
