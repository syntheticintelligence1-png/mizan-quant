"""Generate polished 4-panel diagnostic figure for Engine 2 Hook-Mode BnB."""
from __future__ import annotations

import os
import sys

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import numpy as np
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import qualia

from sim.evaluate import get_shocks
from sim.engine2_env import evaluate_engine2_solver
from sim.plot_style import PALETTE, REGIME_LABELS
from strategies.baseline_mizan_v0 import MizanV0Engine2
from strategies.exp_l1_e2_mode_bnb import HookModeBnBSolver


def render_diagnostics(svg_path: str = "figures/l1_e2_mode_bnb_diagnostics.svg", preview_png: str | None = None) -> None:
    shocks = get_shocks(split="dev")
    res_v0 = evaluate_engine2_solver(MizanV0Engine2(), shocks, split="dev")
    res_pure = evaluate_engine2_solver(HookModeBnBSolver(enable_bnb=False), shocks, split="dev")
    res_bnb = evaluate_engine2_solver(HookModeBnBSolver(max_nodes=256, enable_bnb=True), shocks, split="dev")

    diag_solver = HookModeBnBSolver(max_nodes=256, enable_bnb=True, record_diagnostics=True)
    _ = evaluate_engine2_solver(diag_solver, shocks, split="dev")
    bnb_diags = diag_solver.diagnostics[1:]  # skip warm-up call

    os.makedirs(os.path.dirname(svg_path), exist_ok=True)
    fig, axes = plt.subplots(2, 2, figsize=(11.6, 8.2), constrained_layout=True)

    c_bnb = PALETTE["best"]
    c_pure = PALETTE["challenger"]
    c_v0 = PALETTE["regime_c"]
    c_oracle = PALETTE["oracle"]
    c_cap = PALETTE["exploit"]
    c_safe = PALETTE["safe"]

    # Panel 1 (Top-Left): Net Daily Auction Profit by Market Regime
    ax = axes[0, 0]
    regimes = list(REGIME_LABELS.keys())
    short_labels = ["A: Elysium\nNormal", "B: -35% Flash\nCrash", "C: Unichain\nTEE", "D: Mixed-Vol\nFX/Gold"]
    x = np.arange(len(regimes))
    width = 0.25
    v0_vals = [res_v0["per_regime_daily_usd"].get(r, 0.0) for r in regimes]
    pure_vals = [res_pure["per_regime_daily_usd"].get(r, 0.0) for r in regimes]
    bnb_vals = [res_bnb["per_regime_daily_usd"].get(r, 0.0) for r in regimes]

    ax.bar(
        x - width, v0_vals, width * 0.88, color=c_v0,
        label=f"MIZAN v0 Greedy (${res_v0['e2_net_daily_usd']:.2f}/d)",
    )
    ax.bar(
        x, pure_vals, width * 0.88, color=c_pure,
        label=f"Pure Lagrangian Dual (${res_pure['e2_net_daily_usd']:.2f}/d)",
    )
    ax.bar(
        x + width, bnb_vals, width * 0.88, color=c_bnb,
        label=f"Hook-Mode BnB (${res_bnb['e2_net_daily_usd']:.2f}/d)",
    )
    ax.set_xticks(x)
    ax.set_xticklabels(short_labels, fontsize=9.0)
    ax.set_ylabel("Net auction profit (USD/day)")
    ax.set_title("Engine 2 Net Daily Profit by Market Regime")
    ax.set_ylim(0.0, max(bnb_vals) * 1.40)
    ax.legend(fontsize=8.2, loc="upper right", frameon=True)
    ax.grid(True, axis="y", alpha=0.25)

    # Panel 2 (Top-Right): Duality-Gap Shocks where BnB beats Pure Lagrangian by > $0.01
    ax2 = axes[0, 1]
    gains = res_bnb["solver_profits"] - res_pure["solver_profits"]
    gap_idx = np.where(gains > 0.01)[0]
    order = gap_idx[np.argsort(res_bnb["solver_profits"][gap_idx])]
    k = np.arange(1, len(order) + 1)

    ax2.plot(
        k, res_bnb["oracle_profits"][order], color=c_oracle, lw=1.8, ls="--",
        label=f"Offline Grid Oracle (mean ${res_bnb['oracle_profits'][order].mean():.2f})",
    )
    ax2.plot(
        k, res_bnb["solver_profits"][order], color=c_bnb, lw=2.0, marker="o", ms=3.2,
        label=f"Hook-Mode BnB (mean ${res_bnb['solver_profits'][order].mean():.2f})",
    )
    ax2.plot(
        k, res_pure["solver_profits"][order], color=c_pure, lw=1.6, marker="s", ms=2.8, alpha=0.9,
        label=f"Pure Lagrangian Dual (mean ${res_pure['solver_profits'][order].mean():.2f})",
    )
    ax2.plot(
        k, res_v0["solver_profits"][order], color=c_v0, lw=1.45, ls=":", alpha=0.92,
        label=f"MIZAN v0 Greedy (mean ${res_v0['solver_profits'][order].mean():.2f})",
    )
    ax2.set_xlabel(f"Duality-gap shocks (n={len(order)}, sorted by BnB gross profit)")
    ax2.set_ylabel("Gross atomic arb profit (USD)")
    ax2.set_title("Duality-Gap Closure on Hard Non-Convex Hook Shocks")
    ax2.set_xlim(0.5, len(order) + 0.5)
    ax2.set_ylim(0.0, float(np.max(res_bnb["solver_profits"][order])) * 1.15)
    ax2.legend(fontsize=8.0, loc="upper left", frameon=True)
    ax2.grid(True, alpha=0.25)

    # Panel 3 (Bottom-Left): Wall-Clock Solve Latency CDF vs 1.0 ms Block-Race Cap
    ax3 = axes[1, 0]
    cdf = np.linspace(0.0, 100.0, len(res_bnb["latencies_ms"]))
    ax3.plot(
        np.sort(res_pure["latencies_ms"]), cdf, color=c_pure, lw=1.8, ls="-.",
        label=f"Pure Lagrangian (p95={res_pure['e2_p95_latency_ms']:.3f} ms)",
    )
    ax3.plot(
        np.sort(res_bnb["latencies_ms"]), cdf, color=c_bnb, lw=2.1,
        label=f"Hook-Mode BnB (p95={res_bnb['e2_p95_latency_ms']:.3f} ms, max={np.max(res_bnb['latencies_ms']):.3f} ms)",
    )
    ax3.plot(
        np.sort(res_v0["latencies_ms"]), cdf, color=c_v0, lw=1.7, ls=":",
        label=f"MIZAN v0 Greedy (p95={res_v0['e2_p95_latency_ms']:.3f} ms)",
    )
    ax3.axvline(1.0, color=c_cap, lw=1.6, ls="--", label="Hard 1.0 ms block-race cap")
    ax3.set_xlabel("Solve latency per shock (ms)")
    ax3.set_ylabel("Cumulative shocks (%)")
    ax3.set_title("Per-Shock Solve Latency CDF (400 Dev Shocks)")
    ax3.set_xlim(0.0, 1.12)
    ax3.set_ylim(0.0, 102.0)
    # Place legend cleanly in open interior space left of the 1.0 ms line
    ax3.legend(fontsize=7.9, loc="center right", bbox_to_anchor=(0.87, 0.28), frameon=True)
    ax3.grid(True, alpha=0.25)

    # Panel 4 (Bottom-Right): Branch-and-Bound Leaf Evaluation Distribution
    ax4 = axes[1, 1]
    leaves = np.array([d["bnb_leaves"] for d in bnb_diags], dtype=np.int64)
    buckets = ["0\n(Root Exact)", "1", "2–3", "4–8", "9–20", "21–60"]
    counts = [
        int(np.sum(leaves == 0)),
        int(np.sum(leaves == 1)),
        int(np.sum((leaves >= 2) & (leaves <= 3))),
        int(np.sum((leaves >= 4) & (leaves <= 8))),
        int(np.sum((leaves >= 9) & (leaves <= 20))),
        int(np.sum(leaves >= 21)),
    ]
    bx = np.arange(len(buckets))
    bar_colors = [c_safe, c_bnb, c_bnb, c_bnb, c_pure, c_pure]
    bars = ax4.bar(bx, counts, width=0.62, color=bar_colors)
    for bar, cnt in zip(bars, counts):
        ax4.text(
            bar.get_x() + bar.get_width() / 2.0,
            cnt + 4.5,
            f"{cnt}\n({cnt / len(leaves) * 100.0:.1f}%)",
            ha="center",
            va="bottom",
            fontsize=8.2,
        )
    ax4.set_xticks(bx)
    ax4.set_xticklabels(buckets, fontsize=8.8)
    ax4.set_xlabel("Branch-and-bound leaves evaluated per shock (max = 60)")
    ax4.set_ylabel("Number of shocks (n = 400)")
    ax4.set_title("Exact Reduced-Cost & Concave-Overshoot Pruning Efficiency")
    ax4.set_ylim(0.0, max(counts) * 1.27)
    ax4.grid(True, axis="y", alpha=0.25)

    fig.suptitle(
        "Engine 2 Concave-Envelope + Discrete Hook-Mode Branch-and-Bound Diagnostics (Dev Split, 400 Shocks)",
        fontsize=11.3,
        fontweight="bold",
    )
    qualia.style(fig)
    qualia.save_figure(fig, svg_path)
    if preview_png:
        fig.savefig(preview_png, dpi=150, bbox_inches="tight")
    plt.close(fig)


if __name__ == "__main__":
    render_diagnostics(svg_path="figures/l1_e2_mode_bnb_diagnostics.svg")
    print("Saved figures/l1_e2_mode_bnb_diagnostics.svg")
