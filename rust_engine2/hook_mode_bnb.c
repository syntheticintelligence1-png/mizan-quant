/* Zero-Allocation Native C11 Mirror of Project MIZAN Engine 2 HookModeBnBSolver.
 * Compiled with `gcc -O3 -march=native -shared -fPIC hook_mode_bnb.c -lm -o libhook_mode_bnb.so`
 * to benchmark exact bare-metal IEEE-754 performance and bit-parity across all 800 shocks.
 */
#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#define MAX_POOLS 16
#define MAX_MODES 4

typedef struct {
    int32_t kind;      /* 0=v3_multitick, 1=v4_step_fee, 2=v4_afterswap_limit, 3=v4_rebate_tier */
    double base_rate;
    double depth_l;
    double fee_low;
    double fee_high;
    double x_max;
    double gas_usd;
    double kinks[2];
    double extra[6];
} PoolSpecC;

typedef struct {
    int active;
    double x_shift, y_base, a, k, u_lo, u_hi, gas;
    double c, s_hi, s_lo, y_lo, y_hi, x_lo, x_hi, yb_ak, const_h, h_rb;
} ModeC;

typedef struct {
    double rc;
    int mode_idx;
    double y_lo, y_hi, h_mid, h_rb;
} SurvModeC;

typedef struct {
    int pool_idx;
    int n_surv;
    double max_ylo;
    SurvModeC surv[MAX_MODES];
} AmbigPoolC;

static inline ModeC build_mode(
    double xs, double yb, double a, double k, double ulo, double uhi, double gas,
    double rb, double sqrt_rb, double s_min
) {
    ModeC md;
    md.active = 1;
    md.x_shift = xs; md.y_base = yb; md.a = a; md.k = k;
    md.u_lo = ulo; md.u_hi = uhi; md.gas = gas;
    md.c = k * sqrt(a);
    md.s_hi = md.c / (k + uhi);
    md.s_lo = md.c / (k + ulo);
    md.y_lo = yb + a * k * ulo / (k + ulo);
    md.y_hi = yb + a * k * uhi / (k + uhi);
    md.x_lo = xs + ulo;
    md.x_hi = xs + uhi;
    md.yb_ak = yb + a * k;
    md.const_h = k - xs - gas;
    if (s_min <= md.s_hi) md.h_rb = rb * md.y_hi - md.x_hi - gas;
    else if (s_min >= md.s_lo) md.h_rb = rb * md.y_lo - md.x_lo - gas;
    else md.h_rb = rb * md.yb_ak - 2.0 * md.c * sqrt_rb + md.const_h;
    return md;
}

static inline double eval_mode_h(const ModeC *md, double lam, double sqrt_lam, double s) {
    if (!md->active) return 0.0;
    if (s <= md->s_hi) return lam * md->y_hi - md->x_hi - md->gas;
    if (s >= md->s_lo) return lam * md->y_lo - md->x_lo - md->gas;
    return lam * md->yb_ak - 2.0 * md->c * sqrt_lam + md->const_h;
}

static inline void push_if_pos(
    ModeC *out, int *cnt, double xs, double yb, double a, double k, double ulo, double uhi,
    double gas, double rb, double sqrt_rb, double s_min
) {
    if (*cnt < MAX_MODES) {
        ModeC md = build_mode(xs, yb, a, k, ulo, uhi, gas, rb, sqrt_rb, s_min);
        if (md.h_rb > 0.0) {
            out[*cnt] = md;
            (*cnt)++;
        }
    }
}

static int decompose_pool(const PoolSpecC *p, double rb, double sqrt_rb, double s_min, ModeC *out) {
    memset(&out[0], 0, sizeof(ModeC));
    int cnt = 1;
    double g = p->gas_usd;
    if (p->kind == 0) {
        double b1 = p->kinks[0], b2 = p->kinks[1];
        double r1 = p->extra[0], l1 = p->extra[1], r2 = p->extra[2], l2 = p->extra[3], r3 = p->extra[4], l3 = p->extra[5];
        double f = 1.0 - p->fee_low;
        push_if_pos(out, &cnt, 0.0, 0.0, f * r1, l1, 0.0, b1, g, rb, sqrt_rb, s_min);
        double y1 = f * r1 * (l1 * b1) / (l1 + b1);
        if (f * r2 * rb > 1.0) push_if_pos(out, &cnt, b1, y1, f * r2, l2, 0.0, b2 - b1, g, rb, sqrt_rb, s_min);
        double y2 = y1 + f * r2 * (l2 * (b2 - b1)) / (l2 + (b2 - b1));
        if (f * r3 * rb > 1.0) push_if_pos(out, &cnt, b2, y2, f * r3, l3, 0.0, p->x_max - b2, g, rb, sqrt_rb, s_min);
    } else if (p->kind == 1) {
        double theta = p->kinks[0];
        double a_lo = 1.0 - p->fee_low, a_hi = 1.0 - p->fee_high;
        push_if_pos(out, &cnt, 0.0, 0.0, p->base_rate * a_lo, p->depth_l / a_lo, 0.0, theta, g, rb, sqrt_rb, s_min);
        if (theta < p->x_max - 1e-5 && (p->base_rate * a_hi * rb > 1.0))
            push_if_pos(out, &cnt, 0.0, 0.0, p->base_rate * a_hi, p->depth_l / a_hi, theta + 1e-5, p->x_max, g, rb, sqrt_rb, s_min);
    } else if (p->kind == 2) {
        double theta = p->kinks[0];
        double bonus_y = p->extra[0], lim_rate = p->extra[1], lim_l = p->extra[2];
        double a = 1.0 - p->fee_low;
        if (p->base_rate * a * rb > 1.0)
            push_if_pos(out, &cnt, 0.0, 0.0, p->base_rate * a, p->depth_l / a, 0.0, theta - 1e-5, g, rb, sqrt_rb, s_min);
        double eff_pre = theta * a;
        double y_pre = p->base_rate * (p->depth_l * eff_pre) / (p->depth_l + eff_pre);
        push_if_pos(out, &cnt, theta, y_pre + bonus_y, lim_rate * a, lim_l / a, 0.0, p->x_max - theta, g, rb, sqrt_rb, s_min);
    } else if (p->kind == 3) {
        double k0 = p->kinks[0], k1 = p->kinks[1];
        double rebate_mult = p->extra[0], clamp_rate = p->extra[1];
        double a_hi = 1.0 - p->fee_high, a_lo = 1.0 - p->fee_low;
        if (p->base_rate * a_hi * rb > 1.0)
            push_if_pos(out, &cnt, 0.0, 0.0, p->base_rate * a_hi, p->depth_l / a_hi, 0.0, k0 - 1e-5, g, rb, sqrt_rb, s_min);
        push_if_pos(out, &cnt, 0.0, 0.0, p->base_rate * rebate_mult * a_lo, p->depth_l / a_lo, k0, k1, g, rb, sqrt_rb, s_min);
        double eff_k1 = k1 * a_lo;
        double y_k1 = (p->base_rate * rebate_mult) * (p->depth_l * eff_k1) / (p->depth_l + eff_k1);
        if (k1 < p->x_max - 1e-5 && (clamp_rate * rb > 1.0))
            push_if_pos(out, &cnt, k1, y_k1, clamp_rate, 0.25 * p->depth_l, 1e-5, p->x_max - k1, g, rb, sqrt_rb, s_min);
    }
    return cnt;
}

static double solve_waterfill_exact(
    int m, const ModeC all_modes[MAX_POOLS][MAX_MODES], const int chosen[MAX_POOLS],
    double rb_lb, double lb, double lb_sqrt_rb, double base_gas, double s_init, double *out_s
) {
    int any = 0;
    for (int i = 0; i < m; ++i) if (chosen[i] > 0) { any = 1; break; }
    if (!any) { *out_s = s_init; return 0.0; }
    double s = s_init;
    for (int it = 0; it < 8; ++it) {
        double c0 = 0.0, b0 = 0.0;
        for (int i = 0; i < m; ++i) {
            int mi = chosen[i];
            if (mi == 0) continue;
            const ModeC *md = &all_modes[i][mi];
            if (s <= md->s_hi) c0 += md->y_hi;
            else if (s >= md->s_lo) c0 += md->y_lo;
            else { c0 += md->yb_ak; b0 += md->c; }
        }
        double s_new = (c0 + lb) / (b0 + lb_sqrt_rb);
        if (fabs(s_new - s) <= 1e-12 * s_new) { s = s_new; break; }
        s = s_new;
    }
    double inv_s = 1.0 / s, y_tot = 0.0, x_tot = 0.0, g_tot = base_gas;
    for (int i = 0; i < m; ++i) {
        int mi = chosen[i];
        if (mi == 0) continue;
        const ModeC *md = &all_modes[i][mi];
        g_tot += md->gas;
        if (s <= md->s_hi) { y_tot += md->y_hi; x_tot += md->x_hi; }
        else if (s >= md->s_lo) { y_tot += md->y_lo; x_tot += md->x_lo; }
        else { y_tot += md->yb_ak - md->c * s; x_tot += md->x_shift + md->c * inv_s - md->k; }
    }
    *out_s = s;
    if (y_tot <= 0.0) return 0.0;
    return rb_lb * y_tot / (lb + y_tot) - x_tot - g_tot;
}

typedef struct {
    int m, n_ambig, max_nodes, nodes;
    const ModeC (*all_modes)[MAX_MODES];
    const AmbigPoolC *ambig;
    double suf_y_min[MAX_POOLS + 1], suf_y_max[MAX_POOLS + 1], suf_h_mid[MAX_POOLS + 1], suf_h_rb[MAX_POOLS + 1];
    double rb_lb, lb, lb_sqrt_rb, inv_lb_sqrt_rb, base_gas;
    double d_star, s_star, lam_star, y_eq_star, r_star, r_mid;
    double best_prof, best_s;
    int best_modes[MAX_POOLS], cur_modes[MAX_POOLS];
} BnbCtxC;

static void bnb_dfs(BnbCtxC *ctx, int idx, double cum_rc, double y_min_acc, double y_max_acc, double h_mid_acc, double h_rb_acc) {
    double cur_gap = ctx->d_star - ctx->best_prof - 1e-6;
    if (cum_rc >= cur_gap) return;
    if (h_rb_acc + ctx->suf_h_rb[idx] - ctx->base_gas <= ctx->best_prof + 1e-6) return;
    if (ctx->r_mid + h_mid_acc + ctx->suf_h_mid[idx] - ctx->base_gas <= ctx->best_prof + 1e-6) return;
    double y_lo_tot = y_min_acc + ctx->suf_y_min[idx];
    if (y_lo_tot > ctx->y_eq_star) {
        double pen = ctx->r_star - (ctx->rb_lb * y_lo_tot / (ctx->lb + y_lo_tot) - ctx->lam_star * y_lo_tot);
        if (cum_rc + pen >= cur_gap) return;
    }
    double y_hi_tot = y_max_acc + ctx->suf_y_max[idx];
    if (y_hi_tot < ctx->y_eq_star) {
        double pen = ctx->r_star - (ctx->rb_lb * y_hi_tot / (ctx->lb + y_hi_tot) - ctx->lam_star * y_hi_tot);
        if (cum_rc + pen >= cur_gap) return;
    }
    if (idx == ctx->n_ambig) {
        ctx->nodes++;
        double s_wf = ctx->s_star;
        double prof = solve_waterfill_exact(
            ctx->m, ctx->all_modes, ctx->cur_modes,
            ctx->rb_lb, ctx->lb, ctx->lb_sqrt_rb, ctx->base_gas, ctx->s_star, &s_wf
        );
        if (prof > ctx->best_prof) {
            ctx->best_prof = prof;
            memcpy(ctx->best_modes, ctx->cur_modes, sizeof(int) * (size_t)ctx->m);
            ctx->best_s = s_wf;
        }
        return;
    }
    if (ctx->nodes >= ctx->max_nodes) return;

    double y_other_min = y_min_acc + ctx->suf_y_min[idx + 1];
    double s_lb = 0.0, sqrt_lam_ub = 0.0, lam_ub = 0.0;
    if (y_other_min > 0.0) {
        s_lb = (ctx->lb + y_other_min) * ctx->inv_lb_sqrt_rb;
        sqrt_lam_ub = 1.0 / s_lb;
        lam_ub = sqrt_lam_ub * sqrt_lam_ub;
    }
    const AmbigPoolC *ap = &ctx->ambig[idx];
    int p_idx = ap->pool_idx;
    for (int j = 0; j < ap->n_surv; ++j) {
        const SurvModeC *sv = &ap->surv[j];
        double new_rc = cum_rc + sv->rc;
        if (new_rc >= ctx->d_star - ctx->best_prof - 1e-6) break;
        if (s_lb > 0.0 && sv->mode_idx > 0) {
            if (eval_mode_h(&ctx->all_modes[p_idx][sv->mode_idx], lam_ub, sqrt_lam_ub, s_lb) <= 0.0) continue;
        }
        ctx->cur_modes[p_idx] = sv->mode_idx;
        bnb_dfs(ctx, idx + 1, new_rc, y_min_acc + sv->y_lo, y_max_acc + sv->y_hi, h_mid_acc + sv->h_mid, h_rb_acc + sv->h_rb);
        if (ctx->nodes >= ctx->max_nodes) return;
    }
}

static inline void dual_eval(
    int m, const ModeC all_modes[MAX_POOLS][MAX_MODES], const int mode_cnt[MAX_POOLS],
    double s, double lb, double lb_sqrt_rb, double sqrt_rb, double base_gas,
    double *out_d, double *out_diff, int out_mds[MAX_POOLS], double *out_s_newton
) {
    double sqrt_lam = 1.0 / s, lam = sqrt_lam * sqrt_lam;
    double y_sup = 0.0, sum_h = 0.0, c0 = 0.0, b0 = 0.0;
    for (int i = 0; i < m; ++i) {
        double bh = 0.0, by = 0.0;
        int bm = 0;
        for (int k = 1; k < mode_cnt[i]; ++k) {
            const ModeC *md = &all_modes[i][k];
            double h, y;
            if (s <= md->s_hi) { h = lam * md->y_hi - md->x_hi - md->gas; y = md->y_hi; }
            else if (s >= md->s_lo) { h = lam * md->y_lo - md->x_lo - md->gas; y = md->y_lo; }
            else { h = lam * md->yb_ak - 2.0 * md->c * sqrt_lam + md->const_h; y = md->yb_ak - md->c * s; }
            if (h > bh) { bh = h; by = y; bm = k; }
        }
        sum_h += bh; y_sup += by; out_mds[i] = bm;
        if (bm > 0) {
            const ModeC *md = &all_modes[i][bm];
            if (s <= md->s_hi) c0 += md->y_hi;
            else if (s >= md->s_lo) c0 += md->y_lo;
            else { c0 += md->yb_ak; b0 += md->c; }
        }
    }
    double y_eq = lb_sqrt_rb * s - lb;
    double diff_sr = sqrt_rb - sqrt_lam;
    *out_d = lb * diff_sr * diff_sr + sum_h - base_gas;
    *out_diff = y_sup - y_eq;
    *out_s_newton = (c0 + lb) / (b0 + lb_sqrt_rb);
}

double solve_shock_c(
    int m, const PoolSpecC *pools, double rb, double lb, double base_gas, int max_nodes, double *out_alloc
) {
    if (m > MAX_POOLS) m = MAX_POOLS;
    for (int i = 0; i < m; ++i) out_alloc[i] = 0.0;
    double sqrt_rb = sqrt(rb), lb_sqrt_rb = lb * sqrt_rb, rb_lb = rb * lb, s_lo = 1.0 / sqrt_rb;

    ModeC all_modes[MAX_POOLS][MAX_MODES];
    int mode_cnt[MAX_POOLS];
    double max_y = 0.0;
    for (int i = 0; i < m; ++i) {
        mode_cnt[i] = decompose_pool(&pools[i], rb, sqrt_rb, s_lo, all_modes[i]);
        double my = 0.0;
        for (int k = 1; k < mode_cnt[i]; ++k) if (all_modes[i][k].y_hi > my) my = all_modes[i][k].y_hi;
        max_y += my;
    }
    if (max_y <= 0.0) return 0.0;

    double s_hi = (max_y + lb) / lb_sqrt_rb;
    double d_lo, diff_lo, s_n;
    int mds_lo[MAX_POOLS], mds_left[MAX_POOLS], mds_right[MAX_POOLS], mds_c[MAX_POOLS], mds_star[MAX_POOLS];
    memset(mds_right, 0, sizeof(mds_right));
    dual_eval(m, all_modes, mode_cnt, s_lo, lb, lb_sqrt_rb, sqrt_rb, base_gas, &d_lo, &diff_lo, mds_lo, &s_n);
    if (diff_lo <= 0.0 || d_lo <= 0.0) return 0.0;

    double lo = s_lo, hi = s_hi, d_best = d_lo, s_best_d = s_lo;
    memcpy(mds_left, mds_lo, sizeof(int) * (size_t)m);
    double s_cur = (s_n > lo && s_n < hi) ? s_n : 0.5 * (lo + hi);
    double prev_w = hi - lo;
    int stall_cnt = 0;

    for (int it = 0; it < 20; ++it) {
        double d_c, diff_c, s_next;
        dual_eval(m, all_modes, mode_cnt, s_cur, lb, lb_sqrt_rb, sqrt_rb, base_gas, &d_c, &diff_c, mds_c, &s_next);
        if (d_c < d_best) { d_best = d_c; s_best_d = s_cur; }
        if (fabs(diff_c) <= 1e-5 * lb) {
            lo = hi = s_cur;
            memcpy(mds_left, mds_c, sizeof(int) * (size_t)m);
            memcpy(mds_right, mds_c, sizeof(int) * (size_t)m);
            break;
        }
        if (diff_c > 0.0) { lo = s_cur; memcpy(mds_left, mds_c, sizeof(int) * (size_t)m); }
        else { hi = s_cur; memcpy(mds_right, mds_c, sizeof(int) * (size_t)m); }
        double w = hi - lo;
        if (w <= 2e-7 * hi) break;
        if (w > 0.65 * prev_w) stall_cnt++; else stall_cnt = 0;
        prev_w = w;

        int eq_lr = (memcmp(mds_left, mds_right, sizeof(int) * (size_t)m) == 0);
        if (eq_lr && s_next > lo && s_next < hi) { s_cur = s_next; continue; }
        if (stall_cnt == 0 && s_next > lo + 1e-12 * hi && s_next < hi - 1e-12 * hi && fabs(s_next - s_cur) > 1e-11 * hi) {
            s_cur = s_next; continue;
        }
        int chosen = 0;
        if (stall_cnt == 1 && w < 0.03) {
            double sl_l = 1.0 / lo, lam_l = sl_l * sl_l, sl_r = 1.0 / hi, lam_r = sl_r * sl_r;
            for (int i = 0; i < m; ++i) {
                if (mds_left[i] != mds_right[i]) {
                    double dl = eval_mode_h(&all_modes[i][mds_left[i]], lam_l, sl_l, lo)
                              - eval_mode_h(&all_modes[i][mds_right[i]], lam_l, sl_l, lo);
                    double dr = eval_mode_h(&all_modes[i][mds_left[i]], lam_r, sl_r, hi)
                              - eval_mode_h(&all_modes[i][mds_right[i]], lam_r, sl_r, hi);
                    if (dl > 0.0 && dr < 0.0) {
                        double s_jump = lo + w * (dl / (dl - dr));
                        if (s_jump > lo + 0.02 * w && s_jump < hi - 0.02 * w) { s_cur = s_jump; chosen = 1; break; }
                    }
                }
            }
        }
        if (!chosen) { s_cur = 0.5 * (lo + hi); stall_cnt = 0; }
    }

    double s_star;
    if (hi > lo) {
        double sm = 0.5 * (lo + hi), d_mid, dummy_diff, dummy_sn;
        dual_eval(m, all_modes, mode_cnt, sm, lb, lb_sqrt_rb, sqrt_rb, base_gas, &d_mid, &dummy_diff, mds_star, &dummy_sn);
        if (d_mid < d_best) { d_best = d_mid; s_best_d = sm; s_star = sm; }
        else { s_star = s_best_d; }
    } else {
        s_star = s_best_d;
        memcpy(mds_star, mds_left, sizeof(int) * (size_t)m);
    }
    double d_star = d_best;

    double best_prof = 0.0, best_s = s_star;
    int best_modes[MAX_POOLS];
    memset(best_modes, 0, sizeof(best_modes));

    const int *cands[3] = { mds_left, mds_right, mds_star };
    for (int ci = 0; ci < 3; ++ci) {
        double swf = s_star;
        double prof = solve_waterfill_exact(m, all_modes, cands[ci], rb_lb, lb, lb_sqrt_rb, base_gas, s_star, &swf);
        if (prof > best_prof) {
            best_prof = prof;
            memcpy(best_modes, cands[ci], sizeof(int) * (size_t)m);
            best_s = swf;
        }
    }

    double gap = d_star - best_prof;
    if (gap > 1e-5) {
        int diff_idx[MAX_POOLS], n_diff = 0;
        for (int i = 0; i < m; ++i) if (mds_left[i] != mds_right[i]) diff_idx[n_diff++] = i;
        for (int a = 1; a < n_diff; ++a) {
            int key = diff_idx[a];
            double kh = all_modes[key][mds_left[key]].h_rb;
            int b = a;
            while (b > 0 && all_modes[diff_idx[b - 1]][mds_left[diff_idx[b - 1]]].h_rb < kh) {
                diff_idx[b] = diff_idx[b - 1]; b--;
            }
            diff_idx[b] = key;
        }
        if (n_diff > 0) {
            int cur_mds[MAX_POOLS];
            memcpy(cur_mds, mds_right, sizeof(int) * (size_t)m);
            double cur_s = s_star;
            double cur_p = solve_waterfill_exact(m, all_modes, cur_mds, rb_lb, lb, lb_sqrt_rb, base_gas, s_star, &cur_s);
            if (cur_p > best_prof) { best_prof = cur_p; memcpy(best_modes, cur_mds, sizeof(int) * (size_t)m); best_s = cur_s; }
            for (int k = 0; k < n_diff; ++k) {
                int i = diff_idx[k], old = cur_mds[i];
                cur_mds[i] = mds_left[i];
                double swf = cur_s;
                double prof = solve_waterfill_exact(m, all_modes, cur_mds, rb_lb, lb, lb_sqrt_rb, base_gas, cur_s, &swf);
                if (prof > cur_p) {
                    cur_p = prof; cur_s = swf;
                    if (prof > best_prof) { best_prof = prof; memcpy(best_modes, cur_mds, sizeof(int) * (size_t)m); best_s = swf; }
                } else {
                    cur_mds[i] = old;
                }
            }
        }
        gap = d_star - best_prof;
    }

    if (gap > 1e-5) {
        double sqrt_lam_star = 1.0 / s_star, lam_star = sqrt_lam_star * sqrt_lam_star;
        double y_eq_star = lb_sqrt_rb * s_star - lb;
        double diff_sr_star = sqrt_rb - sqrt_lam_star, r_star = lb * diff_sr_star * diff_sr_star;

        double s_mid = 0.5 * (s_lo + s_star), sqrt_lam_mid = 1.0 / s_mid, lam_mid = sqrt_lam_mid * sqrt_lam_mid;
        double diff_sr_mid = sqrt_rb - sqrt_lam_mid, r_mid = lb * diff_sr_mid * diff_sr_mid;

        int fixed_modes[MAX_POOLS];
        memset(fixed_modes, 0, sizeof(fixed_modes));
        double fixed_y_min = 0.0, fixed_y_max = 0.0, fixed_h_mid = 0.0, fixed_h_rb = 0.0;
        AmbigPoolC ambig[MAX_POOLS];
        int n_ambig = 0;

        for (int i = 0; i < m; ++i) {
            if (mode_cnt[i] == 1) continue;
            double h_vals[MAX_MODES];
            h_vals[0] = 0.0;
            double best_h = 0.0;
            for (int k = 1; k < mode_cnt[i]; ++k) {
                double h = eval_mode_h(&all_modes[i][k], lam_star, sqrt_lam_star, s_star);
                h_vals[k] = h;
                if (h > best_h) best_h = h;
            }
            AmbigPoolC ap;
            ap.pool_idx = i; ap.n_surv = 0; ap.max_ylo = 0.0;
            for (int k = 0; k < mode_cnt[i]; ++k) {
                double rc = best_h - h_vals[k];
                if (rc < gap - 1e-6) {
                    const ModeC *md = &all_modes[i][k];
                    double hm = eval_mode_h(md, lam_mid, sqrt_lam_mid, s_mid);
                    ap.surv[ap.n_surv].rc = rc;
                    ap.surv[ap.n_surv].mode_idx = k;
                    ap.surv[ap.n_surv].y_lo = md->y_lo;
                    ap.surv[ap.n_surv].y_hi = md->y_hi;
                    ap.surv[ap.n_surv].h_mid = hm;
                    ap.surv[ap.n_surv].h_rb = md->h_rb;
                    if (md->y_lo > ap.max_ylo) ap.max_ylo = md->y_lo;
                    ap.n_surv++;
                }
            }
            for (int a = 1; a < ap.n_surv; ++a) {
                SurvModeC key = ap.surv[a];
                int b = a;
                while (b > 0 && ap.surv[b - 1].rc > key.rc) { ap.surv[b] = ap.surv[b - 1]; b--; }
                ap.surv[b] = key;
            }
            if (ap.n_surv == 1) {
                SurvModeC sv = ap.surv[0];
                fixed_modes[i] = sv.mode_idx;
                fixed_y_min += sv.y_lo; fixed_y_max += sv.y_hi;
                fixed_h_mid += sv.h_mid; fixed_h_rb += sv.h_rb;
            } else if (ap.n_surv > 1) {
                ambig[n_ambig++] = ap;
            }
        }

        if (n_ambig > 0) {
            for (int a = 1; a < n_ambig; ++a) {
                AmbigPoolC key = ambig[a];
                int b = a;
                while (b > 0 && (ambig[b - 1].max_ylo < key.max_ylo
                    || (ambig[b - 1].max_ylo == key.max_ylo && ambig[b - 1].surv[1].rc < key.surv[1].rc))) {
                    ambig[b] = ambig[b - 1]; b--;
                }
                ambig[b] = key;
            }
            BnbCtxC ctx;
            ctx.m = m; ctx.n_ambig = n_ambig; ctx.max_nodes = max_nodes; ctx.nodes = 0;
            ctx.all_modes = all_modes; ctx.ambig = ambig;
            ctx.rb_lb = rb_lb; ctx.lb = lb; ctx.lb_sqrt_rb = lb_sqrt_rb; ctx.inv_lb_sqrt_rb = 1.0 / lb_sqrt_rb;
            ctx.base_gas = base_gas; ctx.d_star = d_star; ctx.s_star = s_star;
            ctx.lam_star = lam_star; ctx.y_eq_star = y_eq_star; ctx.r_star = r_star; ctx.r_mid = r_mid;
            ctx.best_prof = best_prof; ctx.best_s = best_s;
            memcpy(ctx.best_modes, best_modes, sizeof(int) * (size_t)m);
            memcpy(ctx.cur_modes, fixed_modes, sizeof(int) * (size_t)m);

            ctx.suf_y_min[n_ambig] = ctx.suf_y_max[n_ambig] = ctx.suf_h_mid[n_ambig] = ctx.suf_h_rb[n_ambig] = 0.0;
            for (int idx = n_ambig - 1; idx >= 0; --idx) {
                const AmbigPoolC *ap = &ambig[idx];
                double mn_y = 1e300, mx_y = -1e300, mx_hm = -1e300, mx_hrb = -1e300;
                for (int j = 0; j < ap->n_surv; ++j) {
                    const SurvModeC *sv = &ap->surv[j];
                    if (sv->y_lo < mn_y) mn_y = sv->y_lo;
                    if (sv->y_hi > mx_y) mx_y = sv->y_hi;
                    if (sv->h_mid > mx_hm) mx_hm = sv->h_mid;
                    if (sv->h_rb > mx_hrb) mx_hrb = sv->h_rb;
                }
                ctx.suf_y_min[idx] = ctx.suf_y_min[idx + 1] + mn_y;
                ctx.suf_y_max[idx] = ctx.suf_y_max[idx + 1] + mx_y;
                ctx.suf_h_mid[idx] = ctx.suf_h_mid[idx + 1] + mx_hm;
                ctx.suf_h_rb[idx] = ctx.suf_h_rb[idx + 1] + mx_hrb;
            }
            bnb_dfs(&ctx, 0, 0.0, fixed_y_min, fixed_y_max, fixed_h_mid, fixed_h_rb);
            best_prof = ctx.best_prof;
            memcpy(best_modes, ctx.best_modes, sizeof(int) * (size_t)m);
            best_s = ctx.best_s;
        }
    }

    double inv_s = 1.0 / best_s;
    for (int i = 0; i < m; ++i) {
        int mi = best_modes[i];
        if (mi == 0) continue;
        const ModeC *md = &all_modes[i][mi];
        if (best_s <= md->s_hi) out_alloc[i] = md->x_hi;
        else if (best_s >= md->s_lo) out_alloc[i] = md->x_lo;
        else {
            double xv = md->x_shift + md->c * inv_s - md->k;
            out_alloc[i] = (xv > 1e-6) ? xv : 0.0;
        }
    }
    return best_prof;
}

/* Pure C timing harness to eliminate Python ctypes FFI overhead when measuring true native solve time */
void bench_batch_c(
    int n_shocks, const int *n_pools_arr, const PoolSpecC *pools_flat,
    const double *rb_arr, const double *lb_arr, const double *base_gas_arr,
    int max_nodes, int repeats, double *out_profs, double *out_allocs_flat
) {
    for (int r = 0; r < repeats; ++r) {
        for (int s = 0; s < n_shocks; ++s) {
            out_profs[s] = solve_shock_c(
                n_pools_arr[s], &pools_flat[s * MAX_POOLS],
                rb_arr[s], lb_arr[s], base_gas_arr[s], max_nodes,
                &out_allocs_flat[s * MAX_POOLS]
            );
        }
    }
}
