"""Clean plotting helpers for Project MIZAN coordinator diagnostics."""
from __future__ import annotations

import numpy as np
import matplotlib.pyplot as plt
import qualia
from sim.evm_slots import pade22_decay_v0
from sim.plot_style import PALETTE, REGIME_LABELS


def plot_e1_forensics(v0_out: dict) -> plt.Figure:
    """Two-panel diagnostic exposing MIZAN v0 Engine 1 equity bleed and Padé/exploit failure modes."""
    fig, axes = plt.subplots(1, 2, figsize=(11.5, 4.4), constrained_layout=True)

    # Panel 1: Equity vs HODL normalized to $6,000 across all 4 regimes
    ax = axes[0]
    color_map = {
        "A_elysium_normal": PALETTE["regime_a"],
        "B_flash_crash": PALETTE["regime_b"],
        "C_unichain_tee": PALETTE["regime_c"],
        "D_mixed_vol_tier1": PALETTE["regime_d"],
    }
    for rname, r in v0_out["e1_results"].items():
        hrs = r["t_s"] / 3600.0
        ax.plot(hrs, r["equity_curve"], color=color_map[rname], lw=1.8, label=f"{REGIME_LABELS[rname]} (v0)")
        ax.plot(hrs, r["hodl_curve"], color=color_map[rname], lw=1.0, ls="--", alpha=0.55)
    ax.axhline(6000.0, color=PALETTE["baseline"], lw=0.9, ls=":")
    ax.set_title("MIZAN v0 Equity vs. Passive HODL (dashed) across 4 Regimes")
    ax.set_xlabel("Elapsed simulation time (hours)")
    ax.set_ylabel("Spot portfolio equity (USD)")
    ax.set_ylim(0, 7200)
    ax.legend(fontsize=8.2, loc="lower left", frameon=True)
    ax.grid(True, alpha=0.25)

    # Panel 2: Literal Padé (2,2) decay rebound bug vs true exp(-beta*dt)
    ax2 = axes[1]
    dt = np.linspace(0.0, 50.0, 400)
    u = 0.35 * dt
    true_exp = np.exp(-u)
    pade22 = np.array([pade22_decay_v0(float(ui)) for ui in u])
    mono_p03 = 1.0 / (1.0 + u + 0.5 * u**2 + (u**3) / 6.0)
    ax2.plot(dt, true_exp, color=PALETTE["safe"], lw=2.0, label=r"Exact $e^{-\beta\Delta t}$ ($\beta=0.35\text{ s}^{-1}$)")
    ax2.plot(dt, pade22, color=PALETTE["exploit"], lw=2.0, ls="-.", label=r"MIZAN v0 Padé $(2,2)$ (rebounds $\to +1$)")
    ax2.plot(dt, mono_p03, color=PALETTE["best"], lw=1.8, ls="--", label=r"Monotone Padé $(0,3)$ (strictly decaying)")
    ax2.set_title("Hawkes Decay Failure: Padé (2,2) Rebound on Idle Gaps")
    ax2.set_xlabel(r"Inter-fill idle gap $\Delta t$ (seconds)")
    ax2.set_ylabel("Decay factor")
    ax2.set_ylim(0.0, 1.05)
    ax2.legend(fontsize=8.5, loc="upper right", frameon=True)
    ax2.grid(True, alpha=0.25)

    qualia.style(fig)
    return fig


def plot_e2_baseline_diagnostics(v0_out: dict) -> plt.Figure:
    """Engine 2 baseline gross profit per shock vs Legacy and Global Oracle + latency CDF."""
    e2 = v0_out["e2_results"]
    fig, axes = plt.subplots(1, 2, figsize=(11.5, 4.4), constrained_layout=True)

    # Panel 1: Mean gross & capture distribution by method
    ax = axes[0]
    order = np.argsort(e2["oracle_profits"])
    idx = np.arange(len(order))
    ax.plot(idx, e2["oracle_profits"][order], color=PALETTE["oracle"], lw=1.8, label=f"Global Oracle (mean ${e2['e2_oracle_mean_gross_usd']:.2f})")
    ax.plot(idx, e2["solver_profits"][order], color=PALETTE["best"], lw=1.2, alpha=0.85, label=f"MIZAN v0 (mean ${e2['e2_mean_gross_usd']:.2f}, {e2['e2_opt_capture_pct']:.1f}%)")
    ax.plot(idx, e2["legacy_profits"][order], color=PALETTE["legacy"], lw=1.1, alpha=0.80, label=f"Legacy Greedy/Ternary (mean ${e2['e2_legacy_mean_gross_usd']:.2f})")
    ax.set_title("Engine 2 Non-Convex Split Gross Profit across 400 Shocks")
    ax.set_xlabel("Shock index (sorted by global oracle profit)")
    ax.set_ylabel("Gross atomic arb profit (USD)")
    ax.set_ylim(bottom=0.0)
    ax.legend(fontsize=8.5, loc="upper left", frameon=True)
    ax.grid(True, alpha=0.25)

    # Panel 2: Solve latency distribution vs 1.0 ms hard race cap
    ax2 = axes[1]
    lats = np.sort(e2["latencies_ms"])
    cdf = np.linspace(0.0, 1.0, len(lats))
    ax2.plot(lats, cdf * 100.0, color=PALETTE["best"], lw=2.0, label=f"MIZAN v0 (p95={e2['e2_p95_latency_ms']:.3f} ms)")
    ax2.axvline(1.0, color=PALETTE["exploit"], lw=1.5, ls="--", label="Hard 1.0 ms block-race cap")
    ax2.set_title("Engine 2 Per-Shock Wall-Clock Solve Latency CDF")
    ax2.set_xlabel("Solve latency per shock (ms)")
    ax2.set_ylabel("Cumulative shocks (%)")
    ax2.set_xlim(0.0, max(1.2, float(np.max(lats)) * 1.05))
    ax2.set_ylim(0.0, 102.0)
    ax2.legend(fontsize=8.5, loc="lower right", frameon=True)
    ax2.grid(True, alpha=0.25)

    qualia.style(fig)
    return fig


def plot_campaign_and_holdout(dev_df, holdout_df) -> plt.Figure:
    """Two-panel headline comparison: Dev vs Locked Holdout progression and risk/capture KPIs."""
    fig, axes = plt.subplots(1, 2, figsize=(11.8, 4.5), constrained_layout=True)

    ax = axes[0]
    milestones = [
        ("L1: Zero-Exploit", "L1: Padé(0,3) + Zero-Exploit E1"),
        ("L1: TEE Tax+Vol", "L1: Slot-Aware MEV-Tax + Vol-Calibrated MM"),
        ("L2: MIZAN v1 Fusion", "L2: MIZAN v1 Fusion (E1+E2 + 5 Math Upgrades)"),
        ("L3: MIZAN v2 Champ", "L3: MIZAN v2 (MV-Kalman + InnovGate + BnB)"),
    ]
    labels = [m[0] for m in milestones]
    dev_vals = [float(dev_df.loc[dev_df["approach"] == m[1], "mizan_score"].iloc[0]) for m in milestones]
    ho_vals = [float(holdout_df.loc[holdout_df["label"] == m[0], "mizan_score"].iloc[0]) for m in milestones]

    x = np.arange(len(labels))
    w = 0.34
    b1 = ax.bar(x - w / 2, dev_vals, width=w, color=PALETTE["best"], label="Dev split (seeds 101–104)")
    b2 = ax.bar(x + w / 2, ho_vals, width=w, color=PALETTE["safe"], label="Locked holdout (seeds 201–204)")
    for bars in (b1, b2):
        for bar in bars:
            h = bar.get_height()
            ax.text(bar.get_x() + bar.get_width() / 2, h + 180, f"{h:,.0f}", ha="center", va="bottom", fontsize=7.6)
    ax.set_xticks(x)
    ax.set_xticklabels(labels, fontsize=8.0)
    ax.set_ylabel("MIZAN composite score (higher is better)")
    ax.set_title("Hillclimbing Progression: Dev vs. Locked Unseen Holdout")
    ax.set_ylim(0, max(max(dev_vals), max(ho_vals)) * 1.18)
    ax.legend(fontsize=8.2, loc="upper left", frameon=True)
    ax.grid(True, axis="y", alpha=0.25)

    ax2 = axes[1]
    v0_h = holdout_df.loc[holdout_df["label"] == "Baseline: MIZAN v0"].iloc[0]
    v2_h = holdout_df.loc[holdout_df["label"] == "L3: MIZAN v2 Champ"].iloc[0]
    kpis = ["Worst Max DD\n(%)", "Exploit Leak\n($/10)", "E2 Capture\n(%)", "E2 Net/Day\n($)"]
    v0_k = [v0_h["max_drawdown_pct"], v0_h["exploit_leak_usd"] / 10.0, v0_h["e2_opt_capture_pct"], v0_h["e2_net_daily_usd"]]
    v2_k = [v2_h["max_drawdown_pct"], v2_h["exploit_leak_usd"] / 10.0, v2_h["e2_opt_capture_pct"], v2_h["e2_net_daily_usd"]]
    x2 = np.arange(len(kpis))
    b3 = ax2.bar(x2 - w / 2, v0_k, width=w, color=PALETTE["exploit"], label="Baseline: MIZAN v0 (holdout)")
    b4 = ax2.bar(x2 + w / 2, v2_k, width=w, color=PALETTE["best"], label="MIZAN v2 Champion (holdout)")
    for bars in (b3, b4):
        for bar in bars:
            h = bar.get_height()
            ax2.text(bar.get_x() + bar.get_width() / 2, h + 3.0, f"{h:.1f}", ha="center", va="bottom", fontsize=7.8)
    ax2.set_xticks(x2)
    ax2.set_xticklabels(kpis, fontsize=8.3)
    ax2.set_ylabel("Metric value (see x-axis units)")
    ax2.set_title("Unseen Holdout Verification: Risk, Exploit, and Engine 2")
    ax2.set_ylim(0, max(max(v0_k), max(v2_k)) * 1.18)
    ax2.legend(fontsize=8.2, loc="upper left", frameon=True)
    ax2.grid(True, axis="y", alpha=0.25)

    qualia.style(fig)
    return fig


def plot_holdout_equity_curves(v0_ho: dict, v2_ho: dict) -> plt.Figure:
    """Equity curves on locked unseen holdout: MIZAN v2 Champion vs Passive HODL vs MIZAN v0."""
    fig, axes = plt.subplots(2, 2, figsize=(11.5, 6.8), constrained_layout=True, sharex=True)
    regimes = ["A_elysium_normal", "B_flash_crash", "C_unichain_tee", "D_mixed_vol_tier1"]
    for ax, rname in zip(axes.ravel(), regimes):
        r0 = v0_ho["e1_results"][rname]
        r2 = v2_ho["e1_results"][rname]
        hrs = r2["t_s"] / 3600.0
        ax.plot(hrs, r2["equity_curve"], color=PALETTE["best"], lw=2.0, label=f"MIZAN v2 (DD {r2['max_drawdown_pct']:.1f}%, +${r2['alpha_daily_usd']:.0f}/d)")
        ax.plot(hrs, r2["hodl_curve"], color=PALETTE["baseline"], lw=1.4, ls="--", label=f"Passive HODL (DD {r2['hodl_max_drawdown_pct']:.1f}%)")
        ax.plot(hrs, r0["equity_curve"], color=PALETTE["exploit"], lw=1.3, ls=":", alpha=0.85, label=f"MIZAN v0 (DD {r0['max_drawdown_pct']:.1f}%)")
        ax.set_title(REGIME_LABELS[rname])
        ax.set_ylabel("Spot equity (USD)")
        ax.set_ylim(0, max(float(np.max(r2["equity_curve"])), float(np.max(r2["hodl_curve"])), 6500.0) * 1.08)
        ax.legend(fontsize=7.8, loc="lower left", frameon=True)
        ax.grid(True, alpha=0.25)
    for ax in axes[1, :]:
        ax.set_xlabel("Elapsed simulation time (hours)")
    fig.suptitle("Locked Unseen Holdout Equity Trajectories ($6,000 Pure-Spot Capital, Zero Debt/Perps)", fontsize=11.5)
    qualia.style(fig)
    return fig


