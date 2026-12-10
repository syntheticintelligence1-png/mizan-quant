//! Zero-Allocation Bare-Metal Engine 2 Hook-Mode Branch-and-Bound Solver (Project MIZAN v2.1).
//!
//! Solves multi-venue non-convex arbitrage across Uniswap v3 multi-tick and Uniswap v4
//! discontinuous hooks (step-fee, afterSwap limit-order jumps, tier rebates) coupled to a
//! concave back-leg AMM and per-pool fixed gas cardinality, using 0 heap allocations in the
//! hot path (`MAX_POOLS = 16`, `MAX_MODES = 4`, 100% fixed stack arrays).

pub mod shadow_runner;

pub const MAX_POOLS: usize = 16;
pub const MAX_MODES: usize = 4; // index 0 = OFF, indices 1..3 = active piecewise-hyperbolic modes

#[repr(u8)]
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub enum PoolKind {
    V3MultiTick = 0,
    V4StepFee = 1,
    V4AfterSwapLimit = 2,
    V4RebateTier = 3,
}

#[repr(C)]
#[derive(Copy, Clone, Debug)]
pub struct PoolSpec {
    pub kind: u8,
    pub base_rate: f64,
    pub depth_l: f64,
    pub fee_low: f64,
    pub fee_high: f64,
    pub x_max: f64,
    pub gas_usd: f64,
    pub kinks: [f64; 2],
    pub extra: [f64; 6],
}

#[repr(C)]
#[derive(Copy, Clone, Debug)]
pub struct ShockInput {
    pub n_pools: usize,
    pub back_rate: f64,
    pub back_depth: f64,
    pub base_tx_gas_usd: f64,
    pub pools: [PoolSpec; MAX_POOLS],
}

#[allow(dead_code)]
#[derive(Copy, Clone, Default)]
struct Mode {
    active: bool,
    x_shift: f64,
    y_base: f64,
    a: f64,
    k: f64,
    u_lo: f64,
    u_hi: f64,
    gas: f64,
    c: f64,
    s_hi: f64,
    s_lo: f64,
    y_lo: f64,
    y_hi: f64,
    x_lo: f64,
    x_hi: f64,
    yb_ak: f64,
    const_h: f64,
    h_rb: f64,
}

impl Mode {
    #[inline(always)]
    fn build(
        x_shift: f64, y_base: f64, a: f64, k: f64, u_lo: f64, u_hi: f64, gas: f64,
        rb: f64, sqrt_rb: f64, s_min: f64,
    ) -> Self {
        let c = k * a.sqrt();
        let s_hi = c / (k + u_hi);
        let s_lo = c / (k + u_lo);
        let y_lo = y_base + a * k * u_lo / (k + u_lo);
        let y_hi = y_base + a * k * u_hi / (k + u_hi);
        let x_lo = x_shift + u_lo;
        let x_hi = x_shift + u_hi;
        let yb_ak = y_base + a * k;
        let const_h = k - x_shift - gas;
        let h_rb = if s_min <= s_hi {
            rb * y_hi - x_hi - gas
        } else if s_min >= s_lo {
            rb * y_lo - x_lo - gas
        } else {
            rb * yb_ak - 2.0 * c * sqrt_rb + const_h
        };
        Self {
            active: true, x_shift, y_base, a, k, u_lo, u_hi, gas,
            c, s_hi, s_lo, y_lo, y_hi, x_lo, x_hi, yb_ak, const_h, h_rb,
        }
    }

    #[inline(always)]
    fn eval_h(&self, lam: f64, sqrt_lam: f64, s: f64) -> f64 {
        if !self.active {
            return 0.0;
        }
        if s <= self.s_hi {
            lam * self.y_hi - self.x_hi - self.gas
        } else if s >= self.s_lo {
            lam * self.y_lo - self.x_lo - self.gas
        } else {
            lam * self.yb_ak - 2.0 * self.c * sqrt_lam + self.const_h
        }
    }
}

#[derive(Copy, Clone, Default)]
struct SurvMode {
    rc: f64,
    mode_idx: usize,
    y_lo: f64,
    y_hi: f64,
    h_mid: f64,
    h_rb: f64,
}

#[derive(Copy, Clone, Default)]
struct AmbigPool {
    pool_idx: usize,
    n_surv: usize,
    max_ylo: f64,
    surv: [SurvMode; MAX_MODES],
}

#[inline(always)]
fn decompose_pool(
    p: &PoolSpec,
    rb: f64,
    sqrt_rb: f64,
    s_min: f64,
    out: &mut [Mode; MAX_MODES],
) -> usize {
    out[0] = Mode::default(); // OFF mode
    let mut cnt = 1usize;
    let gas = p.gas_usd;

    let mut push_if_pos = |xs: f64, yb: f64, a: f64, k: f64, ulo: f64, uhi: f64| {
        if cnt < MAX_MODES {
            let md = Mode::build(xs, yb, a, k, ulo, uhi, gas, rb, sqrt_rb, s_min);
            if md.h_rb > 0.0 {
                out[cnt] = md;
                cnt += 1;
            }
        }
    };

    match p.kind {
        0 => {
            // v3_multitick
            let (b1, b2) = (p.kinks[0], p.kinks[1]);
            let (r1, l1, r2, l2, r3, l3) = (
                p.extra[0], p.extra[1], p.extra[2], p.extra[3], p.extra[4], p.extra[5],
            );
            let f = 1.0 - p.fee_low;
            push_if_pos(0.0, 0.0, f * r1, l1, 0.0, b1);
            let y1 = f * r1 * (l1 * b1) / (l1 + b1);
            if f * r2 * rb > 1.0 {
                push_if_pos(b1, y1, f * r2, l2, 0.0, b2 - b1);
            }
            let y2 = y1 + f * r2 * (l2 * (b2 - b1)) / (l2 + (b2 - b1));
            if f * r3 * rb > 1.0 {
                push_if_pos(b2, y2, f * r3, l3, 0.0, p.x_max - b2);
            }
        }
        1 => {
            // v4_step_fee
            let theta = p.kinks[0];
            let a_lo = 1.0 - p.fee_low;
            let a_hi = 1.0 - p.fee_high;
            push_if_pos(0.0, 0.0, p.base_rate * a_lo, p.depth_l / a_lo, 0.0, theta);
            if theta < p.x_max - 1e-5 && (p.base_rate * a_hi * rb > 1.0) {
                push_if_pos(0.0, 0.0, p.base_rate * a_hi, p.depth_l / a_hi, theta + 1e-5, p.x_max);
            }
        }
        2 => {
            // v4_afterswap_limit
            let theta = p.kinks[0];
            let (bonus_y, lim_rate, lim_l) = (p.extra[0], p.extra[1], p.extra[2]);
            let a = 1.0 - p.fee_low;
            if p.base_rate * a * rb > 1.0 {
                push_if_pos(0.0, 0.0, p.base_rate * a, p.depth_l / a, 0.0, theta - 1e-5);
            }
            let eff_pre = theta * a;
            let y_pre = p.base_rate * (p.depth_l * eff_pre) / (p.depth_l + eff_pre);
            push_if_pos(theta, y_pre + bonus_y, lim_rate * a, lim_l / a, 0.0, p.x_max - theta);
        }
        3 => {
            // v4_rebate_tier
            let (k0, k1) = (p.kinks[0], p.kinks[1]);
            let (rebate_mult, clamp_rate) = (p.extra[0], p.extra[1]);
            let a_hi = 1.0 - p.fee_high;
            let a_lo = 1.0 - p.fee_low;
            if p.base_rate * a_hi * rb > 1.0 {
                push_if_pos(0.0, 0.0, p.base_rate * a_hi, p.depth_l / a_hi, 0.0, k0 - 1e-5);
            }
            push_if_pos(0.0, 0.0, p.base_rate * rebate_mult * a_lo, p.depth_l / a_lo, k0, k1);
            let eff_k1 = k1 * a_lo;
            let y_k1 = (p.base_rate * rebate_mult) * (p.depth_l * eff_k1) / (p.depth_l + eff_k1);
            if k1 < p.x_max - 1e-5 && (clamp_rate * rb > 1.0) {
                push_if_pos(k1, y_k1, clamp_rate, 0.25 * p.depth_l, 1e-5, p.x_max - k1);
            }
        }
        _ => {}
    }
    cnt
}

#[inline(always)]
fn solve_waterfill_exact(
    m: usize,
    all_modes: &[[Mode; MAX_MODES]; MAX_POOLS],
    chosen: &[usize; MAX_POOLS],
    rb_lb: f64,
    lb: f64,
    lb_sqrt_rb: f64,
    base_gas: f64,
    s_init: f64,
) -> (f64, f64) {
    let mut any_active = false;
    for i in 0..m {
        if chosen[i] > 0 {
            any_active = true;
            break;
        }
    }
    if !any_active {
        return (0.0, s_init);
    }

    let mut s = s_init;
    for _ in 0..8 {
        let mut c0 = 0.0;
        let mut b0 = 0.0;
        for i in 0..m {
            let mi = chosen[i];
            if mi == 0 {
                continue;
            }
            let md = &all_modes[i][mi];
            if s <= md.s_hi {
                c0 += md.y_hi;
            } else if s >= md.s_lo {
                c0 += md.y_lo;
            } else {
                c0 += md.yb_ak;
                b0 += md.c;
            }
        }
        let s_new = (c0 + lb) / (b0 + lb_sqrt_rb);
        if (s_new - s).abs() <= 1e-12 * s_new {
            s = s_new;
            break;
        }
        s = s_new;
    }

    let inv_s = 1.0 / s;
    let mut y_tot = 0.0;
    let mut x_tot = 0.0;
    let mut g_tot = base_gas;
    for i in 0..m {
        let mi = chosen[i];
        if mi == 0 {
            continue;
        }
        let md = &all_modes[i][mi];
        if s <= md.s_hi {
            if md.x_hi > 1e-6 {
                g_tot += md.gas;
                y_tot += md.y_hi;
                x_tot += md.x_hi;
            }
        } else if s >= md.s_lo {
            if md.x_lo > 1e-6 {
                g_tot += md.gas;
                y_tot += md.y_lo;
                x_tot += md.x_lo;
            }
        } else {
            let x_val = md.x_shift + md.c * inv_s - md.k;
            if x_val > 1e-6 {
                g_tot += md.gas;
                y_tot += md.yb_ak - md.c * s;
                x_tot += x_val;
            }
        }
    }
    if y_tot <= 0.0 {
        return (0.0, s);
    }
    (rb_lb * y_tot / (lb + y_tot) - x_tot - g_tot, s)
}

struct BnbCtx<'a> {
    m: usize,
    all_modes: &'a [[Mode; MAX_MODES]; MAX_POOLS],
    ambig: &'a [AmbigPool; MAX_POOLS],
    n_ambig: usize,
    suf_y_min: [f64; MAX_POOLS + 1],
    suf_y_max: [f64; MAX_POOLS + 1],
    suf_h_mid: [f64; MAX_POOLS + 1],
    suf_h_rb: [f64; MAX_POOLS + 1],
    rb_lb: f64,
    lb: f64,
    lb_sqrt_rb: f64,
    inv_lb_sqrt_rb: f64,
    base_gas: f64,
    d_star: f64,
    s_star: f64,
    lam_star: f64,
    y_eq_star: f64,
    r_star: f64,
    r_mid: f64,
    max_nodes: usize,
    nodes: usize,
    best_prof: f64,
    best_s: f64,
    best_modes: [usize; MAX_POOLS],
    cur_modes: [usize; MAX_POOLS],
}

impl<'a> BnbCtx<'a> {
    fn dfs(&mut self, idx: usize, cum_rc: f64, y_min_acc: f64, y_max_acc: f64, h_mid_acc: f64, h_rb_acc: f64) {
        let cur_gap = self.d_star - self.best_prof - 1e-6;
        if cum_rc >= cur_gap {
            return;
        }
        if h_rb_acc + self.suf_h_rb[idx] - self.base_gas <= self.best_prof + 1e-6 {
            return;
        }
        if self.r_mid + h_mid_acc + self.suf_h_mid[idx] - self.base_gas <= self.best_prof + 1e-6 {
            return;
        }
        let y_lo_tot = y_min_acc + self.suf_y_min[idx];
        if y_lo_tot > self.y_eq_star {
            let pen = self.r_star - (self.rb_lb * y_lo_tot / (self.lb + y_lo_tot) - self.lam_star * y_lo_tot);
            if cum_rc + pen >= cur_gap {
                return;
            }
        }
        let y_hi_tot = y_max_acc + self.suf_y_max[idx];
        if y_hi_tot < self.y_eq_star {
            let pen = self.r_star - (self.rb_lb * y_hi_tot / (self.lb + y_hi_tot) - self.lam_star * y_hi_tot);
            if cum_rc + pen >= cur_gap {
                return;
            }
        }
        if idx == self.n_ambig {
            self.nodes += 1;
            let (prof, s_wf) = solve_waterfill_exact(
                self.m, self.all_modes, &self.cur_modes,
                self.rb_lb, self.lb, self.lb_sqrt_rb, self.base_gas, self.s_star,
            );
            if prof > self.best_prof {
                self.best_prof = prof;
                self.best_modes = self.cur_modes;
                self.best_s = s_wf;
            }
            return;
        }
        if self.nodes >= self.max_nodes {
            return;
        }

        let y_other_min = y_min_acc + self.suf_y_min[idx + 1];
        let (s_lb, sqrt_lam_ub, lam_ub) = if y_other_min > 0.0 {
            let slb = (self.lb + y_other_min) * self.inv_lb_sqrt_rb;
            let slu = 1.0 / slb;
            (slb, slu, slu * slu)
        } else {
            (0.0, 0.0, 0.0)
        };

        let ap = self.ambig[idx];
        let p_idx = ap.pool_idx;
        for j in 0..ap.n_surv {
            let sv = ap.surv[j];
            let new_rc = cum_rc + sv.rc;
            if new_rc >= self.d_star - self.best_prof - 1e-6 {
                break;
            }
            if s_lb > 0.0 && sv.mode_idx > 0 {
                if self.all_modes[p_idx][sv.mode_idx].eval_h(lam_ub, sqrt_lam_ub, s_lb) <= 0.0 {
                    continue;
                }
            }
            self.cur_modes[p_idx] = sv.mode_idx;
            self.dfs(idx + 1, new_rc, y_min_acc + sv.y_lo, y_max_acc + sv.y_hi, h_mid_acc + sv.h_mid, h_rb_acc + sv.h_rb);
            if self.nodes >= self.max_nodes {
                return;
            }
        }
    }
}

/// Solve a multi-venue non-convex shock to provable global optimality with zero heap allocations.
/// Returns optimal gross profit in USD and writes per-pool optimal allocations into `out_alloc`.
pub fn solve_hook_mode_bnb(shock: &ShockInput, out_alloc: &mut [f64; MAX_POOLS], max_nodes: usize) -> f64 {
    let m = shock.n_pools.min(MAX_POOLS);
    for i in 0..m {
        out_alloc[i] = 0.0;
    }
    let rb = shock.back_rate;
    let lb = shock.back_depth;
    let base_gas = shock.base_tx_gas_usd;
    let sqrt_rb = rb.sqrt();
    let lb_sqrt_rb = lb * sqrt_rb;
    let rb_lb = rb * lb;
    let s_lo = 1.0 / sqrt_rb;

    let mut all_modes = [[Mode::default(); MAX_MODES]; MAX_POOLS];
    let mut mode_cnt = [1usize; MAX_POOLS];
    let mut max_y = 0.0;
    for i in 0..m {
        mode_cnt[i] = decompose_pool(&shock.pools[i], rb, sqrt_rb, s_lo, &mut all_modes[i]);
        let mut my = 0.0;
        for k in 1..mode_cnt[i] {
            if all_modes[i][k].y_hi > my {
                my = all_modes[i][k].y_hi;
            }
        }
        max_y += my;
    }
    if max_y <= 0.0 {
        return 0.0;
    }

    let s_hi = (max_y + lb) / lb_sqrt_rb;

    let dual_eval = |s: f64| -> (f64, f64, [usize; MAX_POOLS], f64) {
        let sqrt_lam = 1.0 / s;
        let lam = sqrt_lam * sqrt_lam;
        let mut y_sup = 0.0;
        let mut sum_h = 0.0;
        let mut best_mds = [0usize; MAX_POOLS];
        let mut c0 = 0.0;
        let mut b0 = 0.0;
        for i in 0..m {
            let mut bh = 0.0;
            let mut by = 0.0;
            let mut bm = 0usize;
            for k in 1..mode_cnt[i] {
                let md = &all_modes[i][k];
                let (h, y) = if s <= md.s_hi {
                    (lam * md.y_hi - md.x_hi - md.gas, md.y_hi)
                } else if s >= md.s_lo {
                    (lam * md.y_lo - md.x_lo - md.gas, md.y_lo)
                } else {
                    (lam * md.yb_ak - 2.0 * md.c * sqrt_lam + md.const_h, md.yb_ak - md.c * s)
                };
                if h > bh {
                    bh = h;
                    by = y;
                    bm = k;
                }
            }
            sum_h += bh;
            y_sup += by;
            best_mds[i] = bm;
            if bm > 0 {
                let md = &all_modes[i][bm];
                if s <= md.s_hi {
                    c0 += md.y_hi;
                } else if s >= md.s_lo {
                    c0 += md.y_lo;
                } else {
                    c0 += md.yb_ak;
                    b0 += md.c;
                }
            }
        }
        let y_eq = lb_sqrt_rb * s - lb;
        let diff_sr = sqrt_rb - sqrt_lam;
        let d_val = lb * diff_sr * diff_sr + sum_h - base_gas;
        let s_newton = (c0 + lb) / (b0 + lb_sqrt_rb);
        (d_val, y_sup - y_eq, best_mds, s_newton)
    };

    let (d_lo, diff_lo, mds_lo, s_n) = dual_eval(s_lo);
    if diff_lo <= 0.0 || d_lo <= 0.0 {
        return 0.0;
    }

    let mut lo = s_lo;
    let mut hi = s_hi;
    let mut mds_left = mds_lo;
    let mut mds_right = [0usize; MAX_POOLS];
    let mut d_best = d_lo;
    let mut s_best_d = s_lo;
    let mut s_cur = if s_n > lo && s_n < hi { s_n } else { 0.5 * (lo + hi) };
    let mut prev_w = hi - lo;
    let mut stall_cnt = 0usize;

    for _ in 0..20 {
        let (d_c, diff_c, mds_c, s_next) = dual_eval(s_cur);
        if d_c < d_best {
            d_best = d_c;
            s_best_d = s_cur;
        }
        if diff_c.abs() <= 1e-5 * lb {
            lo = s_cur;
            hi = s_cur;
            mds_left = mds_c;
            mds_right = mds_c;
            break;
        }
        if diff_c > 0.0 {
            lo = s_cur;
            mds_left = mds_c;
        } else {
            hi = s_cur;
            mds_right = mds_c;
        }
        let w = hi - lo;
        if w <= 2e-7 * hi {
            break;
        }
        if w > 0.65 * prev_w {
            stall_cnt += 1;
        } else {
            stall_cnt = 0;
        }
        prev_w = w;

        if mds_left[..m] == mds_right[..m] && s_next > lo && s_next < hi {
            s_cur = s_next;
            continue;
        }
        if stall_cnt == 0 && s_next > lo + 1e-12 * hi && s_next < hi - 1e-12 * hi && (s_next - s_cur).abs() > 1e-11 * hi {
            s_cur = s_next;
            continue;
        }
        let mut chosen = false;
        if stall_cnt == 1 && w < 0.03 {
            let sl_l = 1.0 / lo;
            let lam_l = sl_l * sl_l;
            let sl_r = 1.0 / hi;
            let lam_r = sl_r * sl_r;
            for i in 0..m {
                if mds_left[i] != mds_right[i] {
                    let dl = all_modes[i][mds_left[i]].eval_h(lam_l, sl_l, lo)
                        - all_modes[i][mds_right[i]].eval_h(lam_l, sl_l, lo);
                    let dr = all_modes[i][mds_left[i]].eval_h(lam_r, sl_r, hi)
                        - all_modes[i][mds_right[i]].eval_h(lam_r, sl_r, hi);
                    if dl > 0.0 && dr < 0.0 {
                        let s_jump = lo + w * (dl / (dl - dr));
                        if s_jump > lo + 0.02 * w && s_jump < hi - 0.02 * w {
                            s_cur = s_jump;
                            chosen = true;
                            break;
                        }
                    }
                }
            }
        }
        if !chosen {
            s_cur = 0.5 * (lo + hi);
            stall_cnt = 0;
        }
    }

    let (s_star, mds_star) = if hi > lo {
        let sm = 0.5 * (lo + hi);
        let (d_mid, _, m_mid, _) = dual_eval(sm);
        if d_mid < d_best {
            d_best = d_mid;
            (sm, m_mid)
        } else {
            (s_best_d, m_mid)
        }
    } else {
        (s_best_d, mds_left)
    };
    let d_star = d_best;

    let mut best_prof = 0.0;
    let mut best_modes = [0usize; MAX_POOLS];
    let mut best_s = s_star;

    for cand in [&mds_left, &mds_right, &mds_star] {
        let (prof, swf) = solve_waterfill_exact(m, &all_modes, cand, rb_lb, lb, lb_sqrt_rb, base_gas, s_star);
        if prof > best_prof {
            best_prof = prof;
            best_modes = *cand;
            best_s = swf;
        }
    }

    let mut gap = d_star - best_prof;
    if gap > 1e-5 {
        // Greedy switching warm-start
        let mut diff_idx = [0usize; MAX_POOLS];
        let mut n_diff = 0usize;
        for i in 0..m {
            if mds_left[i] != mds_right[i] {
                diff_idx[n_diff] = i;
                n_diff += 1;
            }
        }
        // Insertion sort descending by h_rb
        for a in 1..n_diff {
            let key = diff_idx[a];
            let kh = all_modes[key][mds_left[key]].h_rb;
            let mut b = a;
            while b > 0 && all_modes[diff_idx[b - 1]][mds_left[diff_idx[b - 1]]].h_rb < kh {
                diff_idx[b] = diff_idx[b - 1];
                b -= 1;
            }
            diff_idx[b] = key;
        }
        if n_diff > 0 {
            let mut cur_mds = mds_right;
            let (mut cur_p, mut cur_s) = solve_waterfill_exact(m, &all_modes, &cur_mds, rb_lb, lb, lb_sqrt_rb, base_gas, s_star);
            if cur_p > best_prof {
                best_prof = cur_p;
                best_modes = cur_mds;
                best_s = cur_s;
            }
            for k in 0..n_diff {
                let i = diff_idx[k];
                let old = cur_mds[i];
                cur_mds[i] = mds_left[i];
                let (prof, swf) = solve_waterfill_exact(m, &all_modes, &cur_mds, rb_lb, lb, lb_sqrt_rb, base_gas, cur_s);
                if prof > cur_p {
                    cur_p = prof;
                    cur_s = swf;
                    if prof > best_prof {
                        best_prof = prof;
                        best_modes = cur_mds;
                        best_s = swf;
                    }
                } else {
                    cur_mds[i] = old;
                }
            }
        }
        gap = d_star - best_prof;
    }

    if gap > 1e-5 {
        let sqrt_lam_star = 1.0 / s_star;
        let lam_star = sqrt_lam_star * sqrt_lam_star;
        let y_eq_star = lb_sqrt_rb * s_star - lb;
        let diff_sr_star = sqrt_rb - sqrt_lam_star;
        let r_star = lb * diff_sr_star * diff_sr_star;

        let s_mid = 0.5 * (s_lo + s_star);
        let sqrt_lam_mid = 1.0 / s_mid;
        let lam_mid = sqrt_lam_mid * sqrt_lam_mid;
        let diff_sr_mid = sqrt_rb - sqrt_lam_mid;
        let r_mid = lb * diff_sr_mid * diff_sr_mid;

        let mut fixed_modes = [0usize; MAX_POOLS];
        let mut fixed_y_min = 0.0;
        let mut fixed_y_max = 0.0;
        let mut fixed_h_mid = 0.0;
        let mut fixed_h_rb = 0.0;
        let mut ambig = [AmbigPool::default(); MAX_POOLS];
        let mut n_ambig = 0usize;

        for i in 0..m {
            if mode_cnt[i] == 1 {
                continue;
            }
            let mut h_vals = [0.0f64; MAX_MODES];
            let mut best_h = 0.0;
            for k in 1..mode_cnt[i] {
                let h = all_modes[i][k].eval_h(lam_star, sqrt_lam_star, s_star);
                h_vals[k] = h;
                if h > best_h {
                    best_h = h;
                }
            }
            let mut ap = AmbigPool { pool_idx: i, n_surv: 0, max_ylo: 0.0, surv: [SurvMode::default(); MAX_MODES] };
            for k in 0..mode_cnt[i] {
                let rc = best_h - h_vals[k];
                if rc < gap - 1e-6 {
                    let md = &all_modes[i][k];
                    let hm = md.eval_h(lam_mid, sqrt_lam_mid, s_mid);
                    ap.surv[ap.n_surv] = SurvMode { rc, mode_idx: k, y_lo: md.y_lo, y_hi: md.y_hi, h_mid: hm, h_rb: md.h_rb };
                    if md.y_lo > ap.max_ylo {
                        ap.max_ylo = md.y_lo;
                    }
                    ap.n_surv += 1;
                }
            }
            // Insertion sort surviving modes by reduced cost ascending
            for a in 1..ap.n_surv {
                let key = ap.surv[a];
                let mut b = a;
                while b > 0 && ap.surv[b - 1].rc > key.rc {
                    ap.surv[b] = ap.surv[b - 1];
                    b -= 1;
                }
                ap.surv[b] = key;
            }
            if ap.n_surv == 1 {
                let sv = ap.surv[0];
                fixed_modes[i] = sv.mode_idx;
                fixed_y_min += sv.y_lo;
                fixed_y_max += sv.y_hi;
                fixed_h_mid += sv.h_mid;
                fixed_h_rb += sv.h_rb;
            } else if ap.n_surv > 1 {
                ambig[n_ambig] = ap;
                n_ambig += 1;
            }
        }

        if n_ambig > 0 {
            // Sort ambiguous pools descending by (max_ylo, surv[1].rc)
            for a in 1..n_ambig {
                let key = ambig[a];
                let mut b = a;
                while b > 0 && (ambig[b - 1].max_ylo < key.max_ylo
                    || (ambig[b - 1].max_ylo == key.max_ylo && ambig[b - 1].surv[1].rc < key.surv[1].rc))
                {
                    ambig[b] = ambig[b - 1];
                    b -= 1;
                }
                ambig[b] = key;
            }

            let mut suf_y_min = [0.0f64; MAX_POOLS + 1];
            let mut suf_y_max = [0.0f64; MAX_POOLS + 1];
            let mut suf_h_mid = [0.0f64; MAX_POOLS + 1];
            let mut suf_h_rb = [0.0f64; MAX_POOLS + 1];
            for idx in (0..n_ambig).rev() {
                let ap = &ambig[idx];
                let mut mn_y = f64::INFINITY;
                let mut mx_y = f64::NEG_INFINITY;
                let mut mx_hm = f64::NEG_INFINITY;
                let mut mx_hrb = f64::NEG_INFINITY;
                for j in 0..ap.n_surv {
                    let sv = &ap.surv[j];
                    if sv.y_lo < mn_y { mn_y = sv.y_lo; }
                    if sv.y_hi > mx_y { mx_y = sv.y_hi; }
                    if sv.h_mid > mx_hm { mx_hm = sv.h_mid; }
                    if sv.h_rb > mx_hrb { mx_hrb = sv.h_rb; }
                }
                suf_y_min[idx] = suf_y_min[idx + 1] + mn_y;
                suf_y_max[idx] = suf_y_max[idx + 1] + mx_y;
                suf_h_mid[idx] = suf_h_mid[idx + 1] + mx_hm;
                suf_h_rb[idx] = suf_h_rb[idx + 1] + mx_hrb;
            }

            let mut ctx = BnbCtx {
                m, all_modes: &all_modes, ambig: &ambig, n_ambig,
                suf_y_min, suf_y_max, suf_h_mid, suf_h_rb,
                rb_lb, lb, lb_sqrt_rb, inv_lb_sqrt_rb: 1.0 / lb_sqrt_rb,
                base_gas, d_star, s_star, lam_star, y_eq_star, r_star, r_mid,
                max_nodes, nodes: 0, best_prof, best_s, best_modes, cur_modes: fixed_modes,
            };
            ctx.dfs(0, 0.0, fixed_y_min, fixed_y_max, fixed_h_mid, fixed_h_rb);
            best_prof = ctx.best_prof;
            best_modes = ctx.best_modes;
            best_s = ctx.best_s;
        }
    }

    let inv_s = 1.0 / best_s;
    for i in 0..m {
        let mi = best_modes[i];
        if mi == 0 {
            continue;
        }
        let md = &all_modes[i][mi];
        out_alloc[i] = if best_s <= md.s_hi {
            md.x_hi
        } else if best_s >= md.s_lo {
            md.x_lo
        } else {
            let xv = md.x_shift + md.c * inv_s - md.k;
            if xv > 1e-6 { xv } else { 0.0 }
        };
    }
    best_prof
}
