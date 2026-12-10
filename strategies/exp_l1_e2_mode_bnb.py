"""Layer 1 Experiment: Engine 2 Upper-Concave Envelope + Exact Hook-Mode Branch-and-Bound.

Reuses MizanV0Engine1 for pure Engine 2 attribution and replaces MizanV0Engine2
with an exact piecewise-hyperbolic concave-mode decomposition coupled to:
  1. Closed-form analytical water-filling in inverse-sqrt shadow price s = 1 / sqrt(lambda).
  2. Safeguarded Newton + mode-switch jump interpolation on the 1D Lagrangian dual D(s)
     (equivalent to the Multiple-Choice Knapsack upper-concave envelope relaxation).
  3. Exact Lagrangian reduced-cost mode elimination + greedy switching warm-start.
  4. Exact discrete Hook-Mode Branch-and-Bound with O(1) multi-point dual bounds,
     exact back-leg concave overshoot/undershoot fathoming, and dynamic lambda_ub
     sub-branch mode elimination.
"""
from __future__ import annotations

import math
from typing import Any
import numpy as np

from sim.engine2_env import PoolSpec, ShockInstance
from strategies.baseline_mizan_v0 import MizanV0Engine1

_SQRT = math.sqrt

# Mode tuple layout (17 floats):
#  0: x_shift   1: y_base    2: A         3: K
#  4: u_lo      5: u_hi      6: gas       7: c = K * sqrt(A)
#  8: s_hi      9: s_lo     10: y_lo     11: y_hi
# 12: x_lo     13: x_hi     14: yb_AK    15: const_h = K - x_shift - gas
# 16: h_rb = h(Rb)
ModeTuple = tuple[float, ...]


def decompose_pool_modes(
    pool: PoolSpec,
    rb: float,
    sqrt_rb: float,
    s_min: float,
    pre_eliminate: bool = True,
) -> list[ModeTuple | None]:
    """Decompose a non-convex venue into exact piecewise-hyperbolic concave modes.

    Every active segment satisfies x = x_shift + u, u in [u_lo, u_hi],
    Phi(x) = y_base + A * K * u / (K + u), with strictly concave derivative in u.
    Mode 0 is always None (OFF, zero gas).
    """
    raw: list[tuple[float, float, float, float, float, float, float]] = []
    kind = pool.kind
    gas = pool.gas_usd

    if kind == "v3_multitick":
        b1, b2 = pool.kinks[0], pool.kinks[1]
        r1, L1, r2, L2, r3, L3 = pool.extra
        f = 1.0 - pool.fee_low
        raw.append((0.0, 0.0, f * r1, L1, 0.0, b1, gas))
        y1 = f * r1 * (L1 * b1) / (L1 + b1)
        if (not pre_eliminate) or (f * r2 * rb > 1.0):
            raw.append((b1, y1, f * r2, L2, 0.0, b2 - b1, gas))
        y2 = y1 + f * r2 * (L2 * (b2 - b1)) / (L2 + (b2 - b1))
        if (not pre_eliminate) or (f * r3 * rb > 1.0):
            raw.append((b2, y2, f * r3, L3, 0.0, pool.x_max - b2, gas))

    elif kind == "v4_step_fee":
        theta = pool.kinks[0]
        a_lo = 1.0 - pool.fee_low
        a_hi = 1.0 - pool.fee_high
        raw.append((0.0, 0.0, pool.base_rate * a_lo, pool.depth_L / a_lo, 0.0, theta, gas))
        if theta < pool.x_max - 1e-5 and ((not pre_eliminate) or (pool.base_rate * a_hi * rb > 1.0)):
            raw.append((0.0, 0.0, pool.base_rate * a_hi, pool.depth_L / a_hi, theta + 1e-5, pool.x_max, gas))

    elif kind == "v4_afterswap_limit":
        theta = pool.kinks[0]
        bonus_y, lim_rate, lim_L = pool.extra
        a = 1.0 - pool.fee_low
        if (not pre_eliminate) or (pool.base_rate * a * rb > 1.0):
            raw.append((0.0, 0.0, pool.base_rate * a, pool.depth_L / a, 0.0, theta - 1e-5, gas))
        eff_pre = theta * a
        y_pre = pool.base_rate * (pool.depth_L * eff_pre) / (pool.depth_L + eff_pre)
        raw.append((theta, y_pre + bonus_y, lim_rate * a, lim_L / a, 0.0, pool.x_max - theta, gas))

    elif kind == "v4_rebate_tier":
        k0, k1 = pool.kinks[0], pool.kinks[1]
        rebate_mult, clamp_rate = pool.extra
        a_hi = 1.0 - pool.fee_high
        a_lo = 1.0 - pool.fee_low
        if (not pre_eliminate) or (pool.base_rate * a_hi * rb > 1.0):
            raw.append((0.0, 0.0, pool.base_rate * a_hi, pool.depth_L / a_hi, 0.0, k0 - 1e-5, gas))
        raw.append((0.0, 0.0, pool.base_rate * rebate_mult * a_lo, pool.depth_L / a_lo, k0, k1, gas))
        eff_k1 = k1 * a_lo
        y_k1 = (pool.base_rate * rebate_mult) * (pool.depth_L * eff_k1) / (pool.depth_L + eff_k1)
        if k1 < pool.x_max - 1e-5 and ((not pre_eliminate) or (clamp_rate * rb > 1.0)):
            raw.append((k1, y_k1, clamp_rate, 0.25 * pool.depth_L, 1e-5, pool.x_max - k1, gas))
    else:
        raise ValueError(f"Unsupported pool kind: {kind}")

    modes: list[ModeTuple | None] = [None]
    for xs, yb, A, K, ulo, uhi, g in raw:
        c = K * _SQRT(A)
        s_hi = c / (K + uhi)
        s_lo = c / (K + ulo)
        y_lo = yb + A * K * ulo / (K + ulo)
        y_hi = yb + A * K * uhi / (K + uhi)
        x_lo = xs + ulo
        x_hi = xs + uhi
        yb_ak = yb + A * K
        const_h = K - xs - g
        if s_min <= s_hi:
            h_rb = rb * y_hi - x_hi - g
        elif s_min >= s_lo:
            h_rb = rb * y_lo - x_lo - g
        else:
            h_rb = rb * yb_ak - 2.0 * c * sqrt_rb + const_h
        if (not pre_eliminate) or (h_rb > 0.0):
            modes.append((
                xs, yb, A, K, ulo, uhi, g, c, s_hi, s_lo,
                y_lo, y_hi, x_lo, x_hi, yb_ak, const_h, h_rb,
            ))
    return modes


def _eval_mode_h(md: ModeTuple | None, lam: float, sqrt_lam: float, s: float) -> float:
    if md is None:
        return 0.0
    if s <= md[8]:
        return lam * md[11] - md[13] - md[6]
    if s >= md[9]:
        return lam * md[10] - md[12] - md[6]
    return lam * md[14] - 2.0 * md[7] * sqrt_lam + md[15]


def _solve_waterfill_exact(
    active_modes: list[ModeTuple],
    rb_lb: float,
    lb: float,
    lb_sqrt_rb: float,
    base_gas: float,
    s_init: float,
) -> tuple[float, float]:
    """Closed-form active-set KKT water-filling in s = 1 / sqrt(lambda).

    Because Y_supply(s) and Y_eq(s) are both linear in s on each active-set regime,
    s = (C0 + Lb) / (B0 + Lb * sqrt(Rb)) converges to machine precision in 1-3 steps.
    """
    if not active_modes:
        return 0.0, s_init
    s = s_init
    for _ in range(8):
        c0 = 0.0
        b0 = 0.0
        for md in active_modes:
            if s <= md[8]:
                c0 += md[11]
            elif s >= md[9]:
                c0 += md[10]
            else:
                c0 += md[14]
                b0 += md[7]
        s_new = (c0 + lb) / (b0 + lb_sqrt_rb)
        if abs(s_new - s) <= 1e-12 * s_new:
            s = s_new
            break
        s = s_new

    inv_s = 1.0 / s
    y_tot = 0.0
    x_tot = 0.0
    g_tot = base_gas
    for md in active_modes:
        g_tot += md[6]
        if s <= md[8]:
            y_tot += md[11]
            x_tot += md[13]
        elif s >= md[9]:
            y_tot += md[10]
            x_tot += md[12]
        else:
            y_tot += md[14] - md[7] * s
            x_tot += md[0] + md[7] * inv_s - md[3]
    if y_tot <= 0.0:
        return 0.0, s
    return rb_lb * y_tot / (lb + y_tot) - x_tot - g_tot, s


def _reconstruct_alloc(chosen_modes: list[ModeTuple | None], s: float, m: int) -> np.ndarray:
    alloc = np.zeros(m, dtype=np.float64)
    inv_s = 1.0 / s
    for i, md in enumerate(chosen_modes):
        if md is None:
            continue
        if s <= md[8]:
            alloc[i] = md[13]
        elif s >= md[9]:
            alloc[i] = md[12]
        else:
            x_val = md[0] + md[7] * inv_s - md[3]
            alloc[i] = x_val if x_val > 1e-6 else 0.0
    return alloc


class HookModeBnBSolver:
    """Exact Concave-Envelope + Discrete Hook-Mode Branch-and-Bound Engine 2 solver."""

    def __init__(
        self,
        max_nodes: int = 256,
        enable_bnb: bool = True,
        pre_eliminate: bool = True,
        use_tight_bounds: bool = True,
        record_diagnostics: bool = False,
    ) -> None:
        self.max_nodes = max_nodes
        self.enable_bnb = enable_bnb
        self.pre_eliminate = pre_eliminate
        self.use_tight_bounds = use_tight_bounds
        self.record_diagnostics = record_diagnostics
        self.diagnostics: list[dict[str, Any]] = []

    def solve(self, shock: ShockInstance) -> np.ndarray:
        pools = shock.pools
        m = len(pools)
        rb = shock.back_rate
        lb = shock.back_depth
        base_gas = shock.base_tx_gas_usd
        sqrt_rb = _SQRT(rb)
        lb_sqrt_rb = lb * sqrt_rb
        rb_lb = rb * lb
        s_lo = 1.0 / sqrt_rb

        pre_elim = self.pre_eliminate
        all_modes = [decompose_pool_modes(p, rb, sqrt_rb, s_lo, pre_elim) for p in pools]

        max_y = 0.0
        for pm in all_modes:
            my = 0.0
            for md in pm[1:]:
                if md is not None and md[11] > my:
                    my = md[11]
            max_y += my
        if max_y <= 0.0:
            if self.record_diagnostics:
                self.diagnostics.append({
                    "shock_id": shock.shock_id, "dual_iters": 0, "root_exact": True,
                    "pure_lag_prof": 0.0, "final_prof": 0.0, "dual_ub": 0.0,
                    "ambig_pools": 0, "bnb_leaves": 0,
                })
            return np.zeros(m, dtype=np.float64)

        s_hi = (max_y + lb) / lb_sqrt_rb

        def dual_eval(s: float) -> tuple[float, float, list[ModeTuple | None], float]:
            sqrt_lam = 1.0 / s
            lam = sqrt_lam * sqrt_lam
            y_sup = 0.0
            sum_h = 0.0
            best_mds: list[ModeTuple | None] = []
            c0 = 0.0
            b0 = 0.0
            for p_modes in all_modes:
                bh = 0.0
                by = 0.0
                bm: ModeTuple | None = None
                for md in p_modes[1:]:
                    if s <= md[8]:
                        h = lam * md[11] - md[13] - md[6]
                        y = md[11]
                    elif s >= md[9]:
                        h = lam * md[10] - md[12] - md[6]
                        y = md[10]
                    else:
                        h = lam * md[14] - 2.0 * md[7] * sqrt_lam + md[15]
                        y = md[14] - md[7] * s
                    if h > bh:
                        bh = h
                        by = y
                        bm = md
                sum_h += bh
                y_sup += by
                best_mds.append(bm)
                if bm is not None:
                    if s <= bm[8]:
                        c0 += bm[11]
                    elif s >= bm[9]:
                        c0 += bm[10]
                    else:
                        c0 += bm[14]
                        b0 += bm[7]
            y_eq = lb_sqrt_rb * s - lb
            diff_sr = sqrt_rb - sqrt_lam
            d_val = lb * diff_sr * diff_sr + sum_h - base_gas
            s_newton = (c0 + lb) / (b0 + lb_sqrt_rb)
            return d_val, y_sup - y_eq, best_mds, s_newton

        d_lo, diff_lo, mds_lo, s_n = dual_eval(s_lo)
        if diff_lo <= 0.0 or d_lo <= 0.0:
            if self.record_diagnostics:
                self.diagnostics.append({
                    "shock_id": shock.shock_id, "dual_iters": 1, "root_exact": True,
                    "pure_lag_prof": 0.0, "final_prof": 0.0, "dual_ub": max(0.0, d_lo),
                    "ambig_pools": 0, "bnb_leaves": 0,
                })
            return np.zeros(m, dtype=np.float64)

        lo = s_lo
        hi = s_hi
        mds_left = mds_lo
        mds_right: list[ModeTuple | None] = [None] * m
        d_best = d_lo
        s_best_d = s_lo

        s_cur = s_n if (lo < s_n < hi) else 0.5 * (lo + hi)
        prev_w = hi - lo
        stall_cnt = 0
        it_cnt = 1

        for _ in range(20):
            it_cnt += 1
            d_c, diff_c, mds_c, s_next = dual_eval(s_cur)
            if d_c < d_best:
                d_best = d_c
                s_best_d = s_cur
            if abs(diff_c) <= 1e-5 * lb:
                lo = hi = s_cur
                mds_left = mds_right = mds_c
                break
            if diff_c > 0.0:
                lo = s_cur
                mds_left = mds_c
            else:
                hi = s_cur
                mds_right = mds_c
            w = hi - lo
            if w <= 2e-7 * hi:
                break
            if w > 0.65 * prev_w:
                stall_cnt += 1
            else:
                stall_cnt = 0
            prev_w = w

            if mds_left == mds_right and lo < s_next < hi:
                s_cur = s_next
                continue
            if stall_cnt == 0 and lo + 1e-12 * hi < s_next < hi - 1e-12 * hi and abs(s_next - s_cur) > 1e-11 * hi:
                s_cur = s_next
                continue
            chosen = False
            if stall_cnt == 1 and w < 0.03:
                sl_l = 1.0 / lo
                lam_l = sl_l * sl_l
                sl_r = 1.0 / hi
                lam_r = sl_r * sl_r
                for i in range(m):
                    ml = mds_left[i]
                    mr = mds_right[i]
                    if ml is not mr:
                        d_l = _eval_mode_h(ml, lam_l, sl_l, lo) - _eval_mode_h(mr, lam_l, sl_l, lo)
                        d_r = _eval_mode_h(ml, lam_r, sl_r, hi) - _eval_mode_h(mr, lam_r, sl_r, hi)
                        if d_l > 0.0 and d_r < 0.0:
                            s_jump = lo + w * (d_l / (d_l - d_r))
                            if lo + 0.02 * w < s_jump < hi - 0.02 * w:
                                s_cur = s_jump
                                chosen = True
                                break
            if not chosen:
                s_cur = 0.5 * (lo + hi)
                stall_cnt = 0

        if hi > lo:
            s_star = 0.5 * (lo + hi)
            d_mid, _, mds_star, _ = dual_eval(s_star)
            if d_mid < d_best:
                d_best = d_mid
                s_best_d = s_star
            else:
                s_star = s_best_d
        else:
            s_star = s_best_d
            mds_star = mds_left
        d_star = d_best

        # Evaluate pure Lagrangian primal candidates (left, right, mid mode vectors)
        best_prof = 0.0
        best_modes: list[ModeTuple | None] = [None] * m
        best_s = s_star

        cands = [mds_left]
        if mds_right != mds_left:
            cands.append(mds_right)
        if mds_star != mds_left and mds_star != mds_right:
            cands.append(mds_star)

        for cand_mds in cands:
            act = [md for md in cand_mds if md is not None]
            prof, s_wf = _solve_waterfill_exact(act, rb_lb, lb, lb_sqrt_rb, base_gas, s_star)
            if prof > best_prof:
                best_prof = prof
                best_modes = list(cand_mds)
                best_s = s_wf

        pure_lag_prof = best_prof
        gap = d_star - best_prof

        if (not self.enable_bnb) or gap <= 1e-5:
            if self.record_diagnostics:
                self.diagnostics.append({
                    "shock_id": shock.shock_id, "dual_iters": it_cnt, "root_exact": gap <= 1e-5,
                    "pure_lag_prof": pure_lag_prof, "final_prof": best_prof, "dual_ub": d_star,
                    "ambig_pools": 0, "bnb_leaves": 0,
                })
            return _reconstruct_alloc(best_modes, best_s, m)

        # Greedy switching warm-start on pools differing between left and right dual limits
        diff_idx = [i for i in range(m) if mds_left[i] is not mds_right[i]]
        if diff_idx:
            diff_idx.sort(key=lambda idx: (mds_left[idx][16] if mds_left[idx] is not None else 0.0), reverse=True)
            cur_mds = list(mds_right)
            cur_act = [md for md in cur_mds if md is not None]
            cur_p, cur_s = _solve_waterfill_exact(cur_act, rb_lb, lb, lb_sqrt_rb, base_gas, s_star)
            if cur_p > best_prof:
                best_prof = cur_p
                best_modes = list(cur_mds)
                best_s = cur_s
            for i in diff_idx:
                trial = list(cur_mds)
                trial[i] = mds_left[i]
                act = [md for md in trial if md is not None]
                prof, s_wf = _solve_waterfill_exact(act, rb_lb, lb, lb_sqrt_rb, base_gas, cur_s)
                if prof > cur_p:
                    cur_p = prof
                    cur_mds = trial
                    cur_s = s_wf
                    if prof > best_prof:
                        best_prof = prof
                        best_modes = list(trial)
                        best_s = s_wf

        gap = d_star - best_prof
        if gap <= 1e-5:
            if self.record_diagnostics:
                self.diagnostics.append({
                    "shock_id": shock.shock_id, "dual_iters": it_cnt, "root_exact": False,
                    "pure_lag_prof": pure_lag_prof, "final_prof": best_prof, "dual_ub": d_star,
                    "ambig_pools": len(diff_idx), "bnb_leaves": 0,
                })
            return _reconstruct_alloc(best_modes, best_s, m)

        # Exact Lagrangian reduced-cost mode fixing + multi-point dual setup
        sqrt_lam_star = 1.0 / s_star
        lam_star = sqrt_lam_star * sqrt_lam_star
        y_eq_star = lb_sqrt_rb * s_star - lb
        diff_sr_star = sqrt_rb - sqrt_lam_star
        r_star = lb * diff_sr_star * diff_sr_star

        s_mid = 0.5 * (s_lo + s_star)
        sqrt_lam_mid = 1.0 / s_mid
        lam_mid = sqrt_lam_mid * sqrt_lam_mid
        diff_sr_mid = sqrt_rb - sqrt_lam_mid
        r_mid = lb * diff_sr_mid * diff_sr_mid

        fixed_modes: list[ModeTuple | None] = [None] * m
        fixed_y_min = 0.0
        fixed_y_max = 0.0
        fixed_h_mid = 0.0
        fixed_h_rb = 0.0
        ambig: list[tuple[int, list[tuple[float, ModeTuple | None, float, float, float, float]], float]] = []

        for i, p_modes in enumerate(all_modes):
            if len(p_modes) == 1:
                continue
            scored: list[tuple[float, ModeTuple | None]] = [(0.0, None)]
            best_h = 0.0
            for md in p_modes[1:]:
                h = _eval_mode_h(md, lam_star, sqrt_lam_star, s_star)
                scored.append((h, md))
                if h > best_h:
                    best_h = h
            surv = []
            for h, md in scored:
                rc = best_h - h
                if rc < gap - 1e-6:
                    if md is None:
                        surv.append((rc, None, 0.0, 0.0, 0.0, 0.0))
                    else:
                        hm = _eval_mode_h(md, lam_mid, sqrt_lam_mid, s_mid)
                        surv.append((rc, md, md[10], md[11], hm, md[16]))
            surv.sort(key=lambda t: t[0])
            if len(surv) == 1:
                _, md0, ylo, yhi, hm, hrb = surv[0]
                fixed_modes[i] = md0
                fixed_y_min += ylo
                fixed_y_max += yhi
                fixed_h_mid += hm
                fixed_h_rb += hrb
            else:
                max_ylo = max(t[2] for t in surv)
                ambig.append((i, surv, max_ylo))

        if not ambig:
            if self.record_diagnostics:
                self.diagnostics.append({
                    "shock_id": shock.shock_id, "dual_iters": it_cnt, "root_exact": False,
                    "pure_lag_prof": pure_lag_prof, "final_prof": best_prof, "dual_ub": d_star,
                    "ambig_pools": 0, "bnb_leaves": 0,
                })
            return _reconstruct_alloc(best_modes, best_s, m)

        # Branch largest minimum-size hook jumps first to trigger overshoot fathoming high in the tree
        ambig.sort(key=lambda item: (item[2], item[1][1][0]), reverse=True)
        n_ambig = len(ambig)

        suf_y_min = [0.0] * (n_ambig + 1)
        suf_y_max = [0.0] * (n_ambig + 1)
        suf_h_mid = [0.0] * (n_ambig + 1)
        suf_h_rb = [0.0] * (n_ambig + 1)
        for idx in range(n_ambig - 1, -1, -1):
            sv = ambig[idx][1]
            suf_y_min[idx] = suf_y_min[idx + 1] + min(t[2] for t in sv)
            suf_y_max[idx] = suf_y_max[idx + 1] + max(t[3] for t in sv)
            suf_h_mid[idx] = suf_h_mid[idx + 1] + max(t[4] for t in sv)
            suf_h_rb[idx] = suf_h_rb[idx + 1] + max(t[5] for t in sv)

        nodes = 0
        cur_modes = list(fixed_modes)
        max_nodes = self.max_nodes
        inv_lb_sqrt_rb = 1.0 / lb_sqrt_rb
        use_tight = self.use_tight_bounds

        def dfs(
            idx: int,
            cum_rc: float,
            y_min_acc: float,
            y_max_acc: float,
            h_mid_acc: float,
            h_rb_acc: float,
        ) -> None:
            nonlocal best_prof, best_modes, best_s, nodes
            cur_gap = d_star - best_prof - 1e-6
            if cum_rc >= cur_gap:
                return
            if use_tight:
                if h_rb_acc + suf_h_rb[idx] - base_gas <= best_prof + 1e-6:
                    return
                if r_mid + h_mid_acc + suf_h_mid[idx] - base_gas <= best_prof + 1e-6:
                    return
                y_lo_tot = y_min_acc + suf_y_min[idx]
                if y_lo_tot > y_eq_star:
                    pen = r_star - (rb_lb * y_lo_tot / (lb + y_lo_tot) - lam_star * y_lo_tot)
                    if cum_rc + pen >= cur_gap:
                        return
                y_hi_tot = y_max_acc + suf_y_max[idx]
                if y_hi_tot < y_eq_star:
                    pen = r_star - (rb_lb * y_hi_tot / (lb + y_hi_tot) - lam_star * y_hi_tot)
                    if cum_rc + pen >= cur_gap:
                        return
            if idx == n_ambig:
                nodes += 1
                act = [md for md in cur_modes if md is not None]
                prof, s_wf = _solve_waterfill_exact(act, rb_lb, lb, lb_sqrt_rb, base_gas, s_star)
                if prof > best_prof:
                    best_prof = prof
                    best_modes = list(cur_modes)
                    best_s = s_wf
                return
            if nodes >= max_nodes:
                return

            # Exact dynamic lambda_ub elimination using guaranteed output of OTHER pools only
            y_other_min = y_min_acc + suf_y_min[idx + 1]
            if use_tight and y_other_min > 0.0:
                s_lb = (lb + y_other_min) * inv_lb_sqrt_rb
                sqrt_lam_ub = 1.0 / s_lb
                lam_ub = sqrt_lam_ub * sqrt_lam_ub
            else:
                s_lb = 0.0
                lam_ub = 0.0
                sqrt_lam_ub = 0.0

            p_idx, surv, _ = ambig[idx]
            for rc, md, ylo, yhi, hm, hrb in surv:
                new_rc = cum_rc + rc
                if new_rc >= d_star - best_prof - 1e-6:
                    break
                if s_lb > 0.0 and md is not None:
                    if _eval_mode_h(md, lam_ub, sqrt_lam_ub, s_lb) <= 0.0:
                        continue
                cur_modes[p_idx] = md
                dfs(idx + 1, new_rc, y_min_acc + ylo, y_max_acc + yhi, h_mid_acc + hm, h_rb_acc + hrb)
                if nodes >= max_nodes:
                    return

        dfs(0, 0.0, fixed_y_min, fixed_y_max, fixed_h_mid, fixed_h_rb)

        if self.record_diagnostics:
            self.diagnostics.append({
                "shock_id": shock.shock_id, "dual_iters": it_cnt, "root_exact": False,
                "pure_lag_prof": pure_lag_prof, "final_prof": best_prof, "dual_ub": d_star,
                "ambig_pools": n_ambig, "bnb_leaves": nodes,
            })
        return _reconstruct_alloc(best_modes, best_s, m)


def build_engine1_strategy() -> MizanV0Engine1:
    """Reuse MizanV0Engine1 unchanged for pure Engine 2 attribution."""
    return MizanV0Engine1()


def build_engine2_solver() -> HookModeBnBSolver:
    """Build exact Upper-Concave Envelope + Discrete Hook-Mode BnB solver."""
    return HookModeBnBSolver(max_nodes=256)
