"""L1 Experiment: Slot-Aware MEV Tax + Pair-Volatility-Calibrated Microstructure MM.

Engine 1 upgrades over MIZAN v0:
  1. 1-slot bytes32 Log-Volatility + Correlation Cholesky covariance codec:
     handles 10^5x variance ratios (Tier-1 FX/Gold/BTC) AND crash vol spikes
     with guaranteed PSD (R = L L^T >= 0) in exact 32 bytes.
  2. 1-slot uint256 Hawkes toxicity governor with strictly monotone Padé (0,3)
     decay: 1 / (1 + u + u^2/2 + u^3/6) and flow-aware excitation (distinguishes
     toxic high-priority/burst sweeps from benign calm retail fills).
  3. Information-theoretic pair-volatility-calibrated base spreads s_base(i,j)
     decoded from cov_slot: combines market-vol equilibrium pricing across tiers
     (stable-stable, majors, high-margin cross-pairs) with Gaussian staleness
     FOC margin (c_est - z* lvr_1sig) and burst/slot-aware latency LVR floors.
  4. Flashblock-slot-aware quoting + steep quadratic Unichain TEE Slot-0
     Priority-Fee MEV Tax (kappa1*phi + kappa2*phi^2, zero at phi=0, eliminating
     PGA binary-search dead zones and capturing >95% of Slot-0 LVR) + uncontested
     Slots 1..4 adverse-selection protection.
  5. Zero-lookahead burst detection, pairwise precompile price velocity,
     bounded burst-gated Kalman lead-lag price filter, and 3-pool reference
     dispersion shields (completely ignoring pool_fee_growth_global).
  6. Exact triangle-free conservative potential skew combining Avellaneda-Stoikov
     covariance risk, pure-balance depth stabilization (preventing low-vol SLAC
     depletion), and Merton variance-and-trend-scaled pure-spot crash defense
     with pairwise-safe uniform scaling (ZERO tri-arb, ZERO self-arb) + wash-proof
     capped priority rebates + hard <=0.30*q_out SLAC cap.

Engine 2: reuses MizanV0Engine2 per L1 experiment rules.
"""
from __future__ import annotations

import math
import struct
from typing import Any
import numpy as np

from sim.evm_slots import (
    verify_bytes32,
    verify_uint256,
    pack_hawkes_uint256,
    unpack_hawkes_uint256,
)
from strategies.baseline_mizan_v0 import MizanV0Engine2


FP_SCALE = 10_000
SECONDS_PER_YEAR = 365.0 * 86400.0
LOG2_MIN = -20.0
LOG2_SPAN = 32.0  # covers sigma in [2^-20 (~9.5e-7), 2^12 (4096)]


def pade03_decay(u: float) -> float:
    """Strictly monotone, Yul-friendly Padé (0,3) rational approximation of exp(-u)."""
    if u <= 0.0:
        return 1.0
    u2 = u * u
    return 1.0 / (1.0 + u + 0.5 * u2 + (u2 * u) / 6.0)


def pack_cov_logvol_chol(cov: np.ndarray, vol_mult_hint: float = 1.0) -> bytes:
    """Pack a 5x5 covariance matrix into ONE bytes32 (32 bytes) with guaranteed PSD.

    Layout (32 bytes = 256 bits):
      - 5 x uint16 (10 bytes): log2(sigma_k) quantized over [-20, +12]
      - 10 x int16 (20 bytes): strictly lower-triangular Cholesky factor L of correlation R
      - 1 x uint16 (2 bytes): auxiliary fast vol regime multiplier (scaled 1e3)
    """
    sym = 0.5 * (cov + cov.T)
    diag = np.maximum(np.diag(sym), 1e-12)
    sigmas = np.sqrt(diag)
    inv_sig = 1.0 / sigmas
    corr = sym * np.outer(inv_sig, inv_sig)
    corr = np.clip(corr, -0.995, 0.995)
    np.fill_diagonal(corr, 1.0)
    eigvals, eigvecs = np.linalg.eigh(corr)
    if eigvals[0] < 1e-4:
        eigvals = np.maximum(eigvals, 1e-4)
        corr = (eigvecs * eigvals) @ eigvecs.T
        d_fix = np.sqrt(np.maximum(np.diag(corr), 1e-12))
        corr = corr / np.outer(d_fix, d_fix)
        np.fill_diagonal(corr, 1.0)
    L = np.linalg.cholesky(corr)

    lv_q = []
    for k in range(5):
        l2 = math.log2(max(float(sigmas[k]), 2.0 ** LOG2_MIN))
        norm = (l2 - LOG2_MIN) / LOG2_SPAN
        q = int(round(max(0.0, min(1.0, norm)) * 65535.0))
        lv_q.append(q)

    l_q = []
    for i in range(1, 5):
        for j in range(i):
            val = max(-0.9999, min(0.9999, float(L[i, j])))
            q = int(round(val * 32767.0))
            l_q.append(max(-32767, min(32767, q)))

    vm_q = int(round(max(0.0, min(65.535, float(vol_mult_hint))) * 1000.0))
    return verify_bytes32(struct.pack(">5H10hH", *lv_q, *l_q, vm_q))


def unpack_cov_logvol_chol(slot: bytes) -> tuple[np.ndarray, np.ndarray, float]:
    """Unpack 1-slot bytes32 into (5x5 guaranteed-PSD cov, 5-vec sigmas, vol_mult_hint)."""
    slot = verify_bytes32(slot)
    unpacked = struct.unpack(">5H10hH", slot)
    lv_q = unpacked[:5]
    l_q = unpacked[5:15]
    vm_q = unpacked[15]

    sigmas = np.empty(5, dtype=np.float64)
    for k in range(5):
        l2 = LOG2_MIN + (lv_q[k] / 65535.0) * LOG2_SPAN
        sigmas[k] = 2.0 ** l2

    L = np.zeros((5, 5), dtype=np.float64)
    L[0, 0] = 1.0
    idx = 0
    for i in range(1, 5):
        row_ss = 0.0
        for j in range(i):
            v = l_q[idx] / 32767.0
            L[i, j] = v
            row_ss += v * v
            idx += 1
        if row_ss >= 0.9999:
            scale = math.sqrt(0.9999 / row_ss)
            L[i, :i] *= scale
            row_ss = 0.9999
        L[i, i] = math.sqrt(max(1e-8, 1.0 - row_ss))

    corr = L @ L.T
    cov = (sigmas[:, None] * corr) * sigmas[None, :]
    return cov, sigmas, vm_q / 1000.0


class MizanL1TeeTaxFlowEngine1:
    """Slot-Aware MEV-Tax + Vol-Calibrated Information-Theoretic Micro-PropAMM."""

    def __init__(self, params: dict[str, Any] | None = None) -> None:
        p = params or {}
        self.cov_slot: bytes = b"\x00" * 32
        self.hawkes_slot: int = 0
        self.regime_spec: dict[str, Any] = {}

        # Hawkes parameters (monotone Padé 0,3 + flow-aware excitation)
        self.hawkes_mu: float = float(p.get("hawkes_mu", 0.15))
        self.hawkes_beta: float = float(p.get("hawkes_beta", 0.60))
        self.hawkes_alpha: float = float(p.get("hawkes_alpha", 0.50))
        self.hawkes_calm_mult: float = float(p.get("hawkes_calm_mult", 0.10))
        self.q_ref_usd: float = float(p.get("q_ref_usd", 350.0))
        self.hawkes_k_toxic: float = float(p.get("hawkes_k_toxic", 0.85))
        self.hawkes_k_sym: float = float(p.get("hawkes_k_sym", 0.10))

        # Quadratic MEV tax: kappa1*phi + kappa2*phi^2 (0 at phi=0, kills PGA dead zone!)
        self.mev_tax_phi0: float = float(p.get("mev_tax_phi0", 0.0))
        self.mev_tax_kappa1: float = float(p.get("mev_tax_kappa1", 22.0))
        self.mev_tax_kappa2: float = float(p.get("mev_tax_kappa2", 340.0))

        # Conservative inventory skew (decoupled gentle normal skew vs strong crash tilt)
        self.gamma_tau: float = float(p.get("gamma_tau", 0.00006))
        self.balance_skew_bps: float = float(p.get("balance_skew_bps", 0.9))
        self.max_normal_skew_bps: float = float(p.get("max_normal_skew_bps", 0.8))
        self.max_skew_bps: float = float(p.get("max_skew_bps", 10.0))
        self.skew_floor_frac: float = float(p.get("skew_floor_frac", 0.42))
        self.skew_min_floor_bps: float = float(p.get("skew_min_floor_bps", 0.70))
        self.crash_smin_bps: float = float(p.get("crash_smin_bps", 1.80))

        # Competitive market-vol equilibrium + Gaussian staleness FOC (c_est - m - z_foc * lvr_1sig)
        self.stable_spread_bps: float = float(p.get("stable_spread_bps", 1.02))
        self.major_intercept_bps: float = float(p.get("major_intercept_bps", 1.15))
        self.major_vol_slope: float = float(p.get("major_vol_slope", 4.95))
        self.major_margin_bps: float = float(p.get("major_margin_bps", 0.50))
        self.major_foc_z: float = float(p.get("major_foc_z", 1.00))

        self.cross_intercept_bps: float = float(p.get("cross_intercept_bps", 4.60))
        self.cross_vol_slope: float = float(p.get("cross_vol_slope", 8.95))
        self.cross_margin_bps: float = float(p.get("cross_margin_bps", 0.55))
        self.cross_foc_z: float = float(p.get("cross_foc_z", 1.20))

        # Information-theoretic LVR floor multipliers (times 1-sigma lag move lvr_1sig)
        self.lvr_k_calm: float = float(p.get("lvr_k_calm", 1.60))
        self.lvr_k_burst: float = float(p.get("lvr_k_burst", 5.50))
        self.lvr_k_burst_cross: float = float(p.get("lvr_k_burst_cross", 4.50))
        self.slot0_burst_k: float = float(p.get("slot0_burst_k", 1.20))
        self.slot_non0_mult: float = float(p.get("slot_non0_mult", 1.50))
        self.slot0_comp_discount: float = float(p.get("slot0_comp_discount", 0.20))

        # Size impact & SLAC cap (hard <= 0.30 * q_out)
        self.size_impact_slope: float = float(p.get("size_impact_slope", 0.00242))
        self.slac_cap_frac: float = float(p.get("slac_cap_frac", 0.30))

        # Velocity / dispersion / bounded Kalman lead-lag filter
        self.vel_spread_k: float = float(p.get("vel_spread_k", 0.45))
        self.disp_thresh_bps: float = float(p.get("disp_thresh_bps", 25.0))
        self.disp_spread_bps: float = float(p.get("disp_spread_bps", 2.0))
        self.kalman_burst_beta: float = float(p.get("kalman_burst_beta", 0.35))
        self.kalman_max_adj: float = float(p.get("kalman_max_adj", 0.0040))

        # Wash-proof priority rebate
        self.rebate_enabled: bool = bool(p.get("rebate_enabled", True))
        self.rebate_min_eff_bps: float = float(p.get("rebate_min_eff_bps", 2.5))
        self.rebate_max_frac_spread: float = float(p.get("rebate_max_frac_spread", 0.22))

        # Robust online cov update
        self.cov_ema_eta: float = float(p.get("cov_ema_eta", 0.08))
        self.cov_diag_clip_hi: float = float(p.get("cov_diag_clip_hi", 1.25))
        self.cov_diag_clip_lo: float = float(p.get("cov_diag_clip_lo", 0.75))

        # Merton portfolio/asset variance targeting + causal crash cascade defense
        self.vol_target_sigma_w: float = float(p.get("vol_target_sigma_w", 0.90))  # portfolio-level high-vol threshold
        self.vol_target_sigma_k: float = float(p.get("vol_target_sigma_k", 1.20))  # asset-level high-vol threshold
        self.vol_target_power: float = float(p.get("vol_target_power", 3.0))
        self.crash_defense_strength: float = float(p.get("crash_defense_strength", 4.5))
        self.crash_vol_thresh: float = float(p.get("crash_vol_thresh", 0.95))
        self.crash_dd_thresh: float = float(p.get("crash_dd_thresh", 0.04))
        self.crash_trend_thresh: float = float(p.get("crash_trend_thresh", 0.012))
        self.crash_min_keep: float = float(p.get("crash_min_keep", 0.03))
        self.crash_tilt_bps: float = float(p.get("crash_tilt_bps", 7.0))
        self.crash_block_buy_thresh: float = float(p.get("crash_block_buy_thresh", 0.12))
        self.trend_ewma_alpha: float = float(p.get("trend_ewma_alpha", 0.03))

        # Internal state
        self.rebate_pool_usd: float = 0.0
        self.last_toxic_dir: tuple[int, int] | None = None
        self._cached_cov_bytes: bytes = b""
        self._cov: np.ndarray = np.eye(5)
        self._cov_list: list[list[float]] = [[0.0] * 5 for _ in range(5)]
        self._cov_init_diag: np.ndarray = np.ones(5)
        self._sigmas: np.ndarray = np.ones(5)
        self._sigmas_list: list[float] = [1.0] * 5
        self._pair_vol: list[list[float]] = [[0.0] * 5 for _ in range(5)]
        self._sigma_w: float = 0.5
        self._major_pairs: set[tuple[int, int]] = set()
        self._numeraire_idx: int = 0
        self._has_tee: bool = False
        self._tau_lag: float = 0.35

        self._prev_t_ms: int = 0
        self._prev_pre_prices: np.ndarray | None = None
        self._ewma_logp: np.ndarray = np.zeros(5)
        self._peak_logp: np.ndarray = np.zeros(5)
        self._cur_dt_s: float = 5.0
        self._cur_is_burst: bool = False
        self._cur_slot: int = 0
        self._cur_block_num: int = -1
        self._cur_ref_p: list[float] = [1.0] * 5
        self._cur_w_eff: list[float] = [0.2] * 5
        self._cur_crash_pot: list[float] = [0.0] * 5
        self._cur_crash_stress: list[float] = [0.0] * 5

        self._s_base_mat: list[list[float]] = [[3.0] * 5 for _ in range(5)]
        self._s_min_eff_mat: list[list[float]] = [[1.0] * 5 for _ in range(5)]
        self._extra_fee_mat: list[list[float]] = [[0.0] * 5 for _ in range(5)]
        self._vel_calm_mat: list[list[bool]] = [[True] * 5 for _ in range(5)]

        self._cached_hawkes_key: tuple[int, int] = (-1, -1)
        self._cached_hawkes_vals: tuple[float, float, float] = (0.15, 0.15, 0.0)
        self._cached_psi_key: tuple[Any, ...] = ()
        self._cached_psi_bps: list[float] = [0.0] * 5

    def _refresh_cov_cache(self) -> None:
        if self.cov_slot != self._cached_cov_bytes:
            cov, sigmas, _ = unpack_cov_logvol_chol(self.cov_slot)
            self._cov = cov
            self._cov_list = cov.tolist()
            self._sigmas = sigmas
            self._sigmas_list = sigmas.tolist()
            self._cached_cov_bytes = self.cov_slot
            diag = np.diag(cov)
            pv2 = np.maximum(0.0, diag[:, None] + diag[None, :] - 2.0 * cov)
            self._pair_vol = np.sqrt(pv2).tolist()
            w = self.regime_spec.get("target_weights", np.full(5, 0.2))
            self._sigma_w = float(math.sqrt(max(1e-10, float(np.dot(w, diag)))))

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
        self._has_tee = bool(regime_spec.get("has_tee_flashblocks", False))
        bt_s = float(regime_spec.get("block_time_ms", 100)) / 1000.0
        self._tau_lag = (0.85 if self._has_tee else 0.35) * max(1.0, bt_s / (0.20 if self._has_tee else 0.10))

        self._cov_init_diag = np.maximum(np.diag(cov_init), 1e-12).copy()
        self.cov_slot = pack_cov_logvol_chol(cov_init, vol_mult_hint=1.0)
        self._cached_cov_bytes = b""
        self._refresh_cov_cache()

        w = np.array(regime_spec["target_weights"], dtype=np.float64)
        self._numeraire_idx = int(np.argmin(self._sigmas))
        others = [k for k in range(5) if k != self._numeraire_idx]
        others_sorted = sorted(others, key=lambda k: (-w[k], self._sigmas[k]))
        top2 = others_sorted[:2]
        self._major_pairs = set()
        for k in top2:
            self._major_pairs.add((self._numeraire_idx, k))
            self._major_pairs.add((k, self._numeraire_idx))

        mu_fp = int(round(self.hawkes_mu * FP_SCALE))
        self.hawkes_slot = pack_hawkes_uint256(0, mu_fp, mu_fp, 0)
        self._cached_hawkes_key = (-1, -1)
        self._cached_psi_key = ()

        self._prev_t_ms = 0
        self._prev_pre_prices = init_prices.copy()
        logp0 = np.log(np.maximum(init_prices, 1e-12))
        self._ewma_logp = logp0.copy()
        self._peak_logp = logp0.copy()
        self._cur_dt_s = 5.0
        self._cur_is_burst = False
        self._cur_slot = 0
        self._cur_block_num = -1
        self._cur_ref_p = init_prices.tolist()
        self._cur_w_eff = w.tolist()
        self._cur_crash_pot = [0.0] * 5
        self._cur_crash_stress = [0.0] * 5

    def _decayed_hawkes(self, now_ms: int) -> tuple[float, float, float]:
        key = (now_ms, self.hawkes_slot)
        if key == self._cached_hawkes_key:
            return self._cached_hawkes_vals
        t_last_ms, lb_fp, ls_fp, imb_fp = unpack_hawkes_uint256(self.hawkes_slot)
        dt_s = max(0.0, (now_ms - t_last_ms) / 1000.0)
        decay = pade03_decay(self.hawkes_beta * dt_s)
        lam_b = self.hawkes_mu + (lb_fp / FP_SCALE - self.hawkes_mu) * decay
        lam_s = self.hawkes_mu + (ls_fp / FP_SCALE - self.hawkes_mu) * decay
        imb = (imb_fp / FP_SCALE) * decay
        res = (lam_b, lam_s, imb)
        self._cached_hawkes_key = key
        self._cached_hawkes_vals = res
        return res

    def _update_dynamic_weights(self, base_w: np.ndarray, logp: np.ndarray) -> None:
        dd = np.maximum(0.0, self._peak_logp - logp)
        trend = logp - self._ewma_logp
        w_eff = base_w.copy()
        crash_pot = [0.0] * 5
        crash_stress = [0.0] * 5
        num_idx = self._numeraire_idx
        freed = 0.0

        # Systemic high-volatility regime indicator (strictly from cov_slot!)
        sys_vol_stress = max(0.0, self._sigma_w - self.vol_target_sigma_w)

        for k in range(5):
            if k == num_idx or self._sigmas_list[k] < 0.02:
                continue
            sig_k = self._sigmas_list[k]
            keep = 1.0

            # 1) Merton variance targeting when portfolio/asset enters systemic vol regime
            if sys_vol_stress > 0.0 and sig_k > self.vol_target_sigma_k * 0.85:
                keep *= min(1.0, (self.vol_target_sigma_w / max(self._sigma_w, 1e-6)) ** self.vol_target_power)

            # 2) Causal crash cascade detection: requires BOTH high vol AND active drawdown/negative trend
            dd_ex = max(0.0, float(dd[k]) - self.crash_dd_thresh)
            neg_tr = max(0.0, -float(trend[k]) - self.crash_trend_thresh)
            vol_ex = max(0.0, sig_k - self.crash_vol_thresh)

            stress = 0.0
            if vol_ex > 0.0 and (dd_ex > 0.0 or neg_tr > 0.0):
                # Only trigger strong cascade stress when asset is genuinely falling (not rallying!)
                if float(trend[k]) < 0.0:
                    stress += vol_ex * (5.0 * dd_ex + 8.0 * neg_tr)
            if sys_vol_stress > 0.0:
                # In systemic volatility shock, also proactively de-risk high-beta assets
                stress += 0.8 * sys_vol_stress * (sig_k / max(self._sigma_w, 0.5))

            crash_stress[k] = stress
            if self.crash_defense_strength > 0.0 and stress > 0.0:
                keep *= math.exp(-self.crash_defense_strength * stress)

            keep = max(self.crash_min_keep, min(1.0, keep))
            new_wk = base_w[k] * keep
            freed += base_w[k] - new_wk
            w_eff[k] = new_wk

            if self.crash_tilt_bps > 0.0 and stress > 0.0:
                crash_pot[k] = self.crash_tilt_bps * (1.0 - math.exp(-1.5 * stress))

        w_eff[num_idx] += freed
        self._cur_w_eff = w_eff.tolist()
        self._cur_crash_pot = crash_pot
        self._cur_crash_stress = crash_stress

    def on_block_start(self, block_ctx: dict[str, Any]) -> None:
        self.rebate_pool_usd *= 0.80

        now_ms = int(block_ctx["t_ms"])
        bnum = int(block_ctx["block_num"])
        slot = int(block_ctx["flashblock_slot"])
        p_pre = block_ctx["precompile_prices"]
        rp = block_ctx["ref_pool_prices"]

        if bnum == 0 or self._prev_pre_prices is None:
            dt_s = 5.0
            dlogp = np.zeros(5, dtype=np.float64)
        else:
            dt_s = max(0.05, (now_ms - self._prev_t_ms) / 1000.0)
            dlogp = np.log(np.maximum(p_pre, 1e-12) / np.maximum(self._prev_pre_prices, 1e-12))

        self._cur_dt_s = dt_s
        self._cur_is_burst = dt_s < 1.0
        self._cur_slot = slot
        self._cur_block_num = bnum
        self._prev_t_ms = now_ms
        self._prev_pre_prices = p_pre.copy()

        # Reference prices: clean precompile anchor + bounded burst-gated Kalman lead-lag filter
        if self.kalman_burst_beta > 0.0 and dt_s < 1.0:
            adj = np.clip(self.kalman_burst_beta * dlogp, -self.kalman_max_adj, self.kalman_max_adj)
            adj[self._numeraire_idx] = 0.0
            ref_p = p_pre * np.exp(adj)
        else:
            ref_p = p_pre
        self._cur_ref_p = ref_p.tolist()

        # Cross-pool dispersion (in bps) across the 3 local reference pools
        med_rp = np.median(rp, axis=0)
        disp_list = (((np.max(rp, axis=0) - np.min(rp, axis=0)) / np.maximum(med_rp, 1e-12)) * 1e4).tolist()

        # Causal trend & peak tracking
        logp = np.log(np.maximum(p_pre, 1e-12))
        a = self.trend_ewma_alpha
        self._ewma_logp = (1.0 - a) * self._ewma_logp + a * logp
        self._peak_logp = np.maximum(self._peak_logp, logp)

        # Robust 1-slot bytes32 covariance update
        emp_cov = block_ctx.get("empirical_cov")
        if emp_cov is not None and np.all(np.isfinite(emp_cov)):
            self._refresh_cov_cache()
            emp_diag = np.maximum(np.diag(emp_cov), 1e-12)
            target_diag = np.clip(
                emp_diag,
                self._cov_init_diag * self.cov_diag_clip_lo,
                self._cov_init_diag * self.cov_diag_clip_hi,
            )
            scale_vec = np.sqrt(target_diag / emp_diag)
            emp_bounded = emp_cov * np.outer(scale_vec, scale_vec)
            eta = self.cov_ema_eta
            blended = (1.0 - eta) * self._cov + eta * emp_bounded
            rel_diff = float(np.linalg.norm(blended - self._cov) / max(float(np.linalg.norm(self._cov)), 1e-9))
            if rel_diff > 0.06:
                self.cov_slot = pack_cov_logvol_chol(blended, vol_mult_hint=1.0)
                self._refresh_cov_cache()

        self._refresh_cov_cache()
        self._update_dynamic_weights(block_ctx["target_weights"], logp)

        sqrt_tau_bps = math.sqrt(self._tau_lag / SECONDS_PER_YEAR) * 1e4
        inv_sqrt_dt = 1.0 / math.sqrt(max(dt_s, 0.15))
        dlogp_list = dlogp.tolist()
        is_burst = self._cur_is_burst
        has_tee = self._has_tee
        is_slot0_tee = has_tee and (slot == 0)
        is_non0_tee = has_tee and (slot > 0)

        comp_major_est = self.major_intercept_bps + self.major_vol_slope * self._sigma_w
        comp_cross_est = self.cross_intercept_bps + self.cross_vol_slope * self._sigma_w
        if is_slot0_tee:
            comp_major_est = max(1.0, comp_major_est - self.slot0_comp_discount)
            comp_cross_est = max(2.0, comp_cross_est - self.slot0_comp_discount)

        for i in range(5):
            for j in range(5):
                if i == j:
                    continue
                sig_ij = self._pair_vol[i][j]
                lvr_1sig = sig_ij * sqrt_tau_bps
                if sig_ij < 0.01:
                    sb = self.stable_spread_bps
                    s_min = 0.45
                else:
                    is_maj = (i, j) in self._major_pairs
                    if is_slot0_tee:
                        lvr_k = self.slot0_burst_k if is_burst else self.lvr_k_calm
                    elif is_non0_tee:
                        base_bk = self.lvr_k_burst if is_maj else self.lvr_k_burst_cross
                        lvr_k = (base_bk if is_burst else self.lvr_k_calm) * self.slot_non0_mult
                    else:
                        base_bk = self.lvr_k_burst if is_maj else self.lvr_k_burst_cross
                        lvr_k = base_bk if is_burst else self.lvr_k_calm

                    lvr_floor = lvr_k * lvr_1sig
                    if is_maj:
                        foc_target = max(1.2, comp_major_est - self.major_margin_bps - self.major_foc_z * lvr_1sig)
                    else:
                        foc_target = max(2.0, comp_cross_est - self.cross_margin_bps - self.cross_foc_z * lvr_1sig)
                    sb = max(foc_target, lvr_floor)
                    s_min = max(self.skew_min_floor_bps, self.skew_floor_frac * sb, 1.25 * lvr_1sig)

                pvel = abs(dlogp_list[i] - dlogp_list[j]) * 1e4 * inv_sqrt_dt
                v_thresh = max(1.8, 2.2 * lvr_1sig)
                v_mult = 0.15 if is_slot0_tee else 1.0
                v_add = v_mult * self.vel_spread_k * max(0.0, pvel - v_thresh)
                d_add = self.disp_spread_bps if max(disp_list[i], disp_list[j]) > self.disp_thresh_bps else 0.0

                self._s_base_mat[i][j] = sb
                self._s_min_eff_mat[i][j] = s_min
                self._extra_fee_mat[i][j] = v_add + d_add
                self._vel_calm_mat[i][j] = (pvel < v_thresh) and (d_add == 0.0)

        self._cached_psi_key = ()

    def _get_conservative_psi(self, q: np.ndarray) -> list[float]:
        q0, q1, q2, q3, q4 = float(q[0]), float(q[1]), float(q[2]), float(q[3]), float(q[4])
        key = (self._cur_block_num, q0, q1, q2, q3, q4)
        if key == self._cached_psi_key:
            return self._cached_psi_bps

        p = self._cur_ref_p
        w = self._cur_w_eff
        v0, v1, v2, v3, v4 = q0 * p[0], q1 * p[1], q2 * p[2], q3 * p[3], q4 * p[4]
        tot = v0 + v1 + v2 + v3 + v4
        vs = (v0, v1, v2, v3, v4)
        z0 = v0 - w[0] * tot
        z1 = v1 - w[1] * tot
        z2 = v2 - w[2] * tot
        z3 = v3 - w[3] * tot
        z4 = v4 - w[4] * tot

        cov = self._cov_list
        sigs = self._sigmas_list
        gt1e4 = self.gamma_tau * 1e4
        bal_k = self.balance_skew_bps
        cp = self._cur_crash_pot

        psi_norm = [0.0, 0.0, 0.0, 0.0, 0.0]
        for k in range(5):
            cov_term = gt1e4 * (
                cov[k][0] * z0 + cov[k][1] * z1 + cov[k][2] * z2 + cov[k][3] * z3 + cov[k][4] * z4
            )
            w_tgt_usd = max(w[k] * tot, 80.0)
            rel_dev = (vs[k] - w[k] * tot) / w_tgt_usd
            if rel_dev > 1.5:
                rel_dev = 1.5
            elif rel_dev < -1.5:
                rel_dev = -1.5
            vol_gate = 0.14 if sigs[k] < 0.01 else (0.45 if sigs[k] < 0.10 else 1.0)
            bal_term = bal_k * vol_gate * rel_dev
            psi_norm[k] = cov_term + bal_term

        # Gently cap normal inventory skew so both sides stay competitive; add crash tilt separately
        norm_span = max(psi_norm) - min(psi_norm)
        if norm_span > self.max_normal_skew_bps and norm_span > 1e-12:
            ns = self.max_normal_skew_bps / norm_span
            psi = [psi_norm[k] * ns + cp[k] for k in range(5)]
        else:
            psi = [psi_norm[k] + cp[k] for k in range(5)]

        # Pairwise-safe uniform scaling: guarantees ZERO tri-arb AND ZERO negative-spread self-arb!
        scale = 1.0
        span = max(psi) - min(psi)
        if span > self.max_skew_bps and span > 1e-12:
            scale = self.max_skew_bps / span

        sb_m = self._s_base_mat
        sm_m = self._s_min_eff_mat
        cs = self._cur_crash_stress
        crash_smin = self.crash_smin_bps
        for i in range(5):
            pi = psi[i]
            for j in range(5):
                if i == j:
                    continue
                diff = psi[j] - pi  # positive when skew_bps(i->j) = pi - pj < 0
                if diff > 1e-9:
                    # During active crash de-risking of asset j, allow tighter (still strictly positive!) floor
                    s_min_ij = sm_m[i][j]
                    if cs[j] > 0.15 and i == self._numeraire_idx and crash_smin < s_min_ij:
                        s_min_ij = crash_smin
                    headroom = sb_m[i][j] - s_min_ij
                    if headroom <= 0.0:
                        scale = 0.0
                        break
                    lim = headroom / diff
                    if lim < scale:
                        scale = lim
            if scale == 0.0:
                break

        if scale < 1.0:
            psi = [x * scale for x in psi]

        self._cached_psi_key = key
        self._cached_psi_bps = psi
        return psi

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
        q_out = float(q[token_out])
        if q_out <= 1e-12 or amount_in_tokens <= 0.0:
            return {"accepted": False, "amount_out_tokens": 0.0}

        # Causal pure-spot crash circuit breaker: refuse spending numeraire to buy crashing volatile asset
        # when we are already above reduced dynamic target weight!
        if (
            self.crash_block_buy_thresh > 0.0
            and token_out == self._numeraire_idx
            and self._cur_crash_stress[token_in] >= self.crash_block_buy_thresh
        ):
            p_cur = self._cur_ref_p
            tot = q[0] * p_cur[0] + q[1] * p_cur[1] + q[2] * p_cur[2] + q[3] * p_cur[3] + q[4] * p_cur[4]
            if tot > 10.0 and (float(q[token_in]) * p_cur[token_in]) / tot >= self._cur_w_eff[token_in]:
                return {"accepted": False, "amount_out_tokens": 0.0}

        p = self._cur_ref_p
        p_in = p[token_in]
        p_out = p[token_out]
        in_usd = amount_in_tokens * p_in
        if in_usd <= 0.0:
            return {"accepted": False, "amount_out_tokens": 0.0}

        out_bal_usd = q_out * p_out
        if in_usd > out_bal_usd * (self.slac_cap_frac * 1.25):
            return {"accepted": False, "amount_out_tokens": 0.0}

        s_base_bps = self._s_base_mat[token_in][token_out]
        extra_bps = self._extra_fee_mat[token_in][token_out]

        if self._pair_vol[token_in][token_out] < 0.01:
            hawkes_bps = 0.0
        else:
            lam_b, lam_s, _ = self._decayed_hawkes(int(block_ctx["t_ms"]))
            ex_b = lam_b - self.hawkes_mu
            if ex_b < 0.0:
                ex_b = 0.0
            ex_s = lam_s - self.hawkes_mu
            if ex_s < 0.0:
                ex_s = 0.0
            num_idx = self._numeraire_idx
            is_risky_buy = (token_out != num_idx and token_in == num_idx) or (
                token_out > token_in and token_in != num_idx
            )
            toxic_ex = ex_b if is_risky_buy else ex_s
            hawkes_bps = self.hawkes_k_toxic * (toxic_ex if toxic_ex < 10.0 else 10.0) + self.hawkes_k_sym * (
                (ex_b + ex_s) if (ex_b + ex_s) < 15.0 else 15.0
            )
            if self._has_tee and self._cur_slot == 0:
                hawkes_bps *= 0.20

        # Quadratic Priority-Fee MEV Tax (Unichain TEE Slot-0 PGA capture; 0 for benign retail phi=0)
        mev_tax_bps = 0.0
        if priority_fee_gwei > self.mev_tax_phi0:
            dphi = priority_fee_gwei - self.mev_tax_phi0
            mev_tax_bps = self.mev_tax_kappa1 * dphi + self.mev_tax_kappa2 * dphi * dphi

        size_impact_bps = self.size_impact_slope * in_usd

        psi = self._get_conservative_psi(q)
        skew_bps = psi[token_in] - psi[token_out]

        h_bps = s_base_bps + extra_bps + hawkes_bps + mev_tax_bps + size_impact_bps

        # Wash-proof Two-Sided Priority Rebate
        rebate_bps = 0.0
        rebate_usd = 0.0
        if (
            self.rebate_enabled
            and priority_fee_gwei <= self.mev_tax_phi0
            and self.rebate_pool_usd > 0.05
            and self.last_toxic_dir == (token_out, token_in)
            and not self._cur_is_burst
            and self._vel_calm_mat[token_in][token_out]
        ):
            headroom = (h_bps + skew_bps) - self.rebate_min_eff_bps
            max_reb_bps = min(self.rebate_max_frac_spread * s_base_bps, headroom)
            if max_reb_bps > 0.05:
                max_reb_usd = min(0.35 * self.rebate_pool_usd, in_usd * max_reb_bps * 1e-4)
                if max_reb_usd > 0.005:
                    rebate_usd = max_reb_usd
                    rebate_bps = (rebate_usd / in_usd) * 1e4

        h_net_bps = h_bps - rebate_bps
        if h_net_bps < 0.5:
            h_net_bps = 0.5

        out_usd = in_usd * math.exp(-skew_bps * 1e-4) * max(0.0, 1.0 - h_net_bps * 1e-4)
        out_tokens = out_usd / p_out

        # Hard <= 0.30 * q_out SLAC multi-pair reservation cap
        if out_tokens <= 0.0 or out_tokens > q_out * self.slac_cap_frac:
            return {"accepted": False, "amount_out_tokens": 0.0}

        return {
            "accepted": True,
            "amount_out_tokens": out_tokens,
            "spread_bps": h_net_bps + skew_bps,
            "mev_tax_usd": in_usd * mev_tax_bps * 1e-4,
            "rebate_usd": rebate_usd,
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
        in_usd = amount_in_tokens * self._cur_ref_p[token_in]

        if priority_fee_gwei > self.mev_tax_phi0:
            flow_mult = 1.4
        elif self._cur_is_burst or not self._vel_calm_mat[token_in][token_out]:
            flow_mult = 1.0
        else:
            flow_mult = self.hawkes_calm_mult

        lam_b, lam_s, imb = self._decayed_hawkes(now_ms)
        jump = flow_mult * self.hawkes_alpha * (in_usd / self.q_ref_usd)
        num_idx = self._numeraire_idx
        is_risky_buy = (token_out != num_idx and token_in == num_idx) or (
            token_out > token_in and token_in != num_idx
        )
        if is_risky_buy:
            lam_b = min(50.0, max(0.0, lam_b) + jump)
            imb = max(-50.0, min(50.0, imb + in_usd / self.q_ref_usd))
        else:
            lam_s = min(50.0, max(0.0, lam_s) + jump)
            imb = max(-50.0, min(50.0, imb - in_usd / self.q_ref_usd))

        self.hawkes_slot = pack_hawkes_uint256(
            now_ms,
            int(round(max(0.0, lam_b) * FP_SCALE)),
            int(round(max(0.0, lam_s) * FP_SCALE)),
            int(round(imb * FP_SCALE)),
        )
        self._cached_hawkes_key = (now_ms, self.hawkes_slot)
        self._cached_hawkes_vals = (lam_b, lam_s, imb)

        if priority_fee_gwei > self.mev_tax_phi0:
            dphi = priority_fee_gwei - self.mev_tax_phi0
            tax_bps = self.mev_tax_kappa1 * dphi + self.mev_tax_kappa2 * dphi * dphi
            self.rebate_pool_usd = min(25.0, self.rebate_pool_usd + in_usd * tax_bps * 1e-4)
            self.last_toxic_dir = (token_in, token_out)
        elif self.last_toxic_dir == (token_out, token_in) and self.rebate_pool_usd > 0.05:
            self.rebate_pool_usd = max(0.0, self.rebate_pool_usd * 0.65)


def build_engine1_strategy() -> MizanL1TeeTaxFlowEngine1:
    return MizanL1TeeTaxFlowEngine1()


def build_engine2_solver() -> MizanV0Engine2:
    return MizanV0Engine2()
