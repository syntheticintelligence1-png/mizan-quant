"""Faithful Project MIZAN v0 Baseline — literal implementation of the pasted spec.

Implements every component as originally specified in sources/mizan_idea.txt:
  Engine 1:
    - 1-slot bytes32 linear int16 5x5 covariance matrix (scale=1e4)
    - Guéant-Lehalle-Tapia / Avellaneda-Stoikov reservation-price skew
    - 1-slot uint256 Hawkes toxicity governor using literal 2nd-order Padé (2,2) decay
    - Asymmetric Hawkes widening (widen toxic side, narrow counter-side)
    - Unichain Priority-Fee MEV Tax + Two-Sided Priority Rebate accumulator
    - Depth-weighted 3-pool median fallback guard on Unichain
    - 25% volatile cap circuit breaker during high Hawkes intensity
  Engine 2:
    - Offline-lifted piecewise evaluator + baseline kink-probing + greedy/local search
"""
from __future__ import annotations

from typing import Any
import math
import numpy as np

from sim.evm_slots import (
    pack_cov_int16_linear,
    unpack_cov_int16_linear,
    pack_hawkes_uint256,
    unpack_hawkes_uint256,
    pade22_decay_v0,
)
from sim.engine2_env import ShockInstance, eval_pool_scalar, eval_shock_profit


FP_SCALE = 10_000  # 1e4 fixed-point scale inside uint64 Hawkes fields


def _weighted_median(values: np.ndarray, weights: np.ndarray) -> float:
    order = np.argsort(values)
    v = values[order]
    w = weights[order]
    cw = np.cumsum(w)
    idx = int(np.searchsorted(cw, 0.5 * cw[-1]))
    return float(v[min(idx, len(v) - 1)])


class MizanV0Engine1:
    """Faithful baseline Engine 1 Micro-PropAMM per the pasted Project MIZAN spec."""

    def __init__(self) -> None:
        self.cov_slot: bytes = b"\x00" * 32
        self.hawkes_slot: int = 0
        self.regime_spec: dict[str, Any] = {}
        self.rebate_pool_usd: float = 0.0
        self.last_toxic_dir: tuple[int, int] | None = None  # (token_in, token_out) of last high-prio swap
        # Spec parameters
        self.gamma_tau: float = 0.00035  # risk aversion * horizon (seconds normalized)
        self.s_base_bps: float = 3.2     # base half-spread bps
        self.hawkes_mu: float = 0.15
        self.hawkes_beta: float = 0.35   # decay rate (1/s)
        self.hawkes_alpha: float = 0.60  # self-excitation jump per Q_ref
        self.q_ref_usd: float = 250.0
        self.mev_tax_kappa: float = 3.8  # bps per (gwei^alpha)
        self.mev_tax_phi0: float = 0.3   # baseline priority fee threshold (gwei)
        self.mev_tax_alpha: float = 0.85

    def init_regime(
        self,
        regime_spec: dict[str, Any],
        cov_init: np.ndarray,
        init_prices: np.ndarray,
        init_balances: np.ndarray,
    ) -> None:
        self.regime_spec = regime_spec
        self.rebate_pool_usd = 0.0
        self.last_toxic_dir = None
        # Pack 5x5 covariance linearly as int16 into ONE bytes32 slot
        self.cov_slot = pack_cov_int16_linear(cov_init, scale=10000.0)
        # Pack initial Hawkes state into ONE uint256 slot
        mu_fp = int(round(self.hawkes_mu * FP_SCALE))
        self.hawkes_slot = pack_hawkes_uint256(0, mu_fp, mu_fp, 0)

    def _ref_prices(self, block_ctx: dict[str, Any]) -> np.ndarray:
        p_pre = block_ctx["precompile_prices"]
        if self.regime_spec.get("has_tee_flashblocks", False):
            # Fallback weighted median across 3 deep local pools blended with anchor
            rp = block_ctx["ref_pool_prices"]
            rw = block_ctx["ref_pool_weights"]
            med = np.array([_weighted_median(rp[:, k], rw) for k in range(5)], dtype=np.float64)
            return 0.5 * p_pre + 0.5 * med
        return p_pre

    def _decayed_hawkes(self, now_ms: int) -> tuple[float, float, float]:
        t_last_ms, lb_fp, ls_fp, imb_fp = unpack_hawkes_uint256(self.hawkes_slot)
        dt_s = max(0.0, (now_ms - t_last_ms) / 1000.0)
        # Literal 2nd-order Padé (2,2) approximation of exp(-beta * dt) from pasted spec!
        u = self.hawkes_beta * dt_s
        decay = pade22_decay_v0(u)
        lam_b = self.hawkes_mu + (lb_fp / FP_SCALE - self.hawkes_mu) * decay
        lam_s = self.hawkes_mu + (ls_fp / FP_SCALE - self.hawkes_mu) * decay
        imb = (imb_fp / FP_SCALE) * decay
        return lam_b, lam_s, imb

    def on_block_start(self, block_ctx: dict[str, Any]) -> None:
        # Decay rebate pool gently across blocks
        self.rebate_pool_usd *= 0.85
        # Repack empirical covariance every time an update arrives
        emp_cov = block_ctx.get("empirical_cov")
        if emp_cov is not None and np.all(np.isfinite(emp_cov)):
            self.cov_slot = pack_cov_int16_linear(emp_cov, scale=10000.0)

    def quote_swap(
        self,
        token_in: int,
        token_out: int,
        amount_in_tokens: float,
        priority_fee_gwei: float,
        block_ctx: dict[str, Any],
        simulate_only: bool = True,
    ) -> dict[str, Any]:
        q = block_ctx["spot_balances"]
        p = self._ref_prices(block_ctx)
        w_star = block_ctx["target_weights"]
        total_v = float(np.dot(q, p))
        if total_v <= 10.0 or q[token_out] <= 1e-12:
            return {"accepted": False, "amount_out_tokens": 0.0}

        in_usd = amount_in_tokens * p[token_in]
        if in_usd <= 0.0:
            return {"accepted": False, "amount_out_tokens": 0.0}

        # Decode 1-slot bytes32 covariance matrix and compute portfolio inventory deviation z
        cov = unpack_cov_int16_linear(self.cov_slot)
        v_q = q * p
        z = v_q - (w_star * total_v)  # dollar deviation vector in R^5

        # Avellaneda-Stoikov reservation-price shift: Delta r_ij = gamma*tau * ((Sigma z)_i - (Sigma z)_j)
        # Taker gives us token_in (+z_i) and takes token_out (-z_j).
        # If (Sigma z)_i - (Sigma z)_j > 0, this swap INCREASES risk -> charge wider spread (reduce output).
        sz = cov @ z
        skew_bps = (self.gamma_tau * (sz[token_in] - sz[token_out])) * 1e4
        # Clamp extreme skew only loosely as in naive fixed-point
        skew_bps = max(-35.0, min(60.0, float(skew_bps)))

        # Unpack 1-slot Hawkes toxicity state with Padé (2,2) decay
        lam_b, lam_s, _ = self._decayed_hawkes(int(block_ctx["t_ms"]))
        # Classify direction: buying risky asset from pool (token_out != 0) vs selling risky asset to pool (token_in != 0)
        is_risky_buy_by_taker = (token_out != 0 and token_in == 0) or (token_out > token_in and token_in != 0)
        if is_risky_buy_by_taker:
            toxic_lam = max(0.0, lam_b - self.hawkes_mu)
            counter_lam = max(0.0, lam_s - self.hawkes_mu)
        else:
            toxic_lam = max(0.0, lam_s - self.hawkes_mu)
            counter_lam = max(0.0, lam_b - self.hawkes_mu)

        # Spec Component 3: widen toxic side, narrow counter-side to invite mean-reversion fills
        hawkes_bps = 4.5 * toxic_lam - 2.2 * counter_lam

        # Hard circuit breaker from Part III.2: if selling USDC for volatile asset during high sell-side Hawkes
        if token_out == 0 and token_in != 0 and lam_s > 1.8:
            # Check volatile exposure fraction
            vol_frac = float(np.sum(v_q[1:])) / total_v
            if vol_frac > 0.75:
                return {"accepted": False, "amount_out_tokens": 0.0}

        # Priority-fee MEV tax (Unichain / PGA): s(phi) = s_base + kappa * max(0, phi - phi0)^alpha + size impact
        mev_tax_bps = 0.0
        if priority_fee_gwei > self.mev_tax_phi0:
            mev_tax_bps = self.mev_tax_kappa * ((priority_fee_gwei - self.mev_tax_phi0) ** self.mev_tax_alpha)
        size_impact_bps = 0.003 * in_usd

        # Two-Sided Priority Rebate (Component 3 Defense 2):
        # Paid as price improvement (negative effective spread) to low-priority counter-direction takers
        rebate_bps = 0.0
        rebate_usd = 0.0
        if (
            priority_fee_gwei <= self.mev_tax_phi0
            and self.rebate_pool_usd > 0.05
            and self.last_toxic_dir is not None
            and self.last_toxic_dir == (token_out, token_in)
        ):
            # Pay up to 70% of rebate pool as negative effective spread price improvement
            rebate_usd = min(0.70 * self.rebate_pool_usd, in_usd * 0.0045)
            rebate_bps = (rebate_usd / in_usd) * 1e4

        total_spread_bps = self.s_base_bps + skew_bps + hawkes_bps + mev_tax_bps + size_impact_bps - rebate_bps
        out_usd = in_usd * (1.0 - total_spread_bps * 1e-4)
        out_tokens = out_usd / p[token_out]

        # Naive independent Aqua-style check: only checks total balance q[token_out], no multi-pair reservation!
        if out_tokens <= 0.0 or out_tokens > q[token_out] * 0.999:
            return {"accepted": False, "amount_out_tokens": 0.0}

        return {
            "accepted": True,
            "amount_out_tokens": float(out_tokens),
            "spread_bps": float(total_spread_bps),
            "mev_tax_usd": float(in_usd * mev_tax_bps * 1e-4),
            "rebate_usd": float(rebate_usd),
        }

    def on_fill(
        self,
        token_in: int,
        token_out: int,
        amount_in_tokens: float,
        amount_out_tokens: float,
        priority_fee_gwei: float,
        block_ctx: dict[str, Any],
    ) -> None:
        now_ms = int(block_ctx["t_ms"])
        p = self._ref_prices(block_ctx)
        in_usd = amount_in_tokens * p[token_in]

        lam_b, lam_s, imb = self._decayed_hawkes(now_ms)
        jump = self.hawkes_alpha * (in_usd / self.q_ref_usd)
        is_risky_buy = (token_out != 0 and token_in == 0) or (token_out > token_in and token_in != 0)
        if is_risky_buy:
            lam_b = min(50.0, max(0.0, lam_b) + jump)
            imb = max(-50.0, min(50.0, imb + in_usd / self.q_ref_usd))
        else:
            lam_s = min(50.0, max(0.0, lam_s) + jump)
            imb = max(-50.0, min(50.0, imb - in_usd / self.q_ref_usd))

        # Re-pack updated Hawkes state into ONE uint256 slot
        self.hawkes_slot = pack_hawkes_uint256(
            now_ms,
            int(round(max(0.0, lam_b) * FP_SCALE)),
            int(round(max(0.0, lam_s) * FP_SCALE)),
            int(round(imb * FP_SCALE)),
        )

        # Update Two-Sided Priority Rebate accumulator
        if priority_fee_gwei > self.mev_tax_phi0:
            tax_bps = self.mev_tax_kappa * ((priority_fee_gwei - self.mev_tax_phi0) ** self.mev_tax_alpha)
            self.rebate_pool_usd += in_usd * tax_bps * 1e-4
            self.last_toxic_dir = (token_in, token_out)
        elif self.last_toxic_dir == (token_out, token_in) and self.rebate_pool_usd > 0.05:
            paid = min(0.70 * self.rebate_pool_usd, in_usd * 0.0045)
            self.rebate_pool_usd = max(0.0, self.rebate_pool_usd - paid)


class MizanV0Engine2:
    """Faithful baseline Engine 2 Non-Convex Hook Split Solver (v0).

    Uses basic interval & kink boundary probing per pool + greedy ordering +
    1-pass local step search (no Lagrangian dual decomposition or global DP yet).
    """

    def solve(self, shock: ShockInstance) -> np.ndarray:
        m = len(shock.pools)
        # Step 1: For each pool independently, probe kink boundaries + coarse points to pick best standalone x_i
        cand_x = np.zeros(m, dtype=np.float64)
        cand_roi = np.zeros(m, dtype=np.float64)
        for i, p in enumerate(shock.pools):
            pts = [0.25 * p.x_max, 0.5 * p.x_max, 0.85 * p.x_max]
            for kv in p.kinks:
                pts.extend([max(1.0, kv - 1.0), kv, min(p.x_max, kv + 1.0)])
            best_x = 0.0
            best_score = 0.0
            for xv in pts:
                yv = eval_pool_scalar(p, xv)
                # Naive standalone valuation at back_rate (ignores concave back-leg slippage!)
                score = shock.back_rate * yv - xv - p.gas_usd
                if score > best_score:
                    best_score = score
                    best_x = xv
            cand_x[i] = best_x
            cand_roi[i] = best_score / max(best_x, 1.0)

        # Step 2: Greedily add pools in descending ROI order while net profit increases
        order = np.argsort(-cand_roi)
        alloc = np.zeros(m, dtype=np.float64)
        cur_prof = 0.0
        for idx in order:
            if cand_x[idx] <= 0.0:
                continue
            trial = alloc.copy()
            trial[idx] = cand_x[idx]
            tp = eval_shock_profit(shock, trial)
            if tp > cur_prof:
                alloc = trial
                cur_prof = tp
            else:
                # Try half-size on this pool
                trial[idx] = 0.5 * cand_x[idx]
                tp2 = eval_shock_profit(shock, trial)
                if tp2 > cur_prof:
                    alloc = trial
                    cur_prof = tp2

        # Step 3: Single pass simple multiplicative scaling (0.5x .. 1.3x)
        best_alloc = alloc
        best_prof = cur_prof
        for mult in (0.6, 0.75, 0.9, 1.1, 1.25):
            trial = np.array([min(alloc[i] * mult, shock.pools[i].x_max) for i in range(m)])
            tp = eval_shock_profit(shock, trial)
            if tp > best_prof:
                best_prof = tp
                best_alloc = trial

        return best_alloc


def build_engine1_strategy() -> MizanV0Engine1:
    return MizanV0Engine1()


def build_engine2_solver() -> MizanV0Engine2:
    return MizanV0Engine2()
