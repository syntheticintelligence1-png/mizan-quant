"""Evaluate L1 Engine 2 Hook-Mode BnB, record leaderboard row + bound outputs, and plot diagnostics."""
from __future__ import annotations

import asyncio
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import numpy as np
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import qualia

from sim.evaluate import evaluate_strategy_module, get_shocks
from sim.engine2_env import evaluate_engine2_solver
from sim.plot_style import PALETTE, REGIME_LABELS
from strategies.baseline_mizan_v0 import MizanV0Engine2
from strategies.exp_l1_e2_mode_bnb import HookModeBnBSolver

TASK_ID = "T-2485b392674a"
APPROACH = "L1: E2 Concave-Env Mode BnB"
REQUIRED_COLS = [
    "mizan_score",
    "e1_net_daily_usd",
    "e1_markout_bps",
    "e2_net_daily_usd",
    "e2_opt_capture_pct",
    "max_drawdown_pct",
    "exploit_leak_usd",
    "e2_p95_latency_ms",
]


def make_diagnostic_figure(
    res_v0: dict,
    res_pure: dict,
    res_bnb: dict,
    bnb_diags: list[dict],
    svg_path: str,
    png_preview_path: str,
) -> None:
    """Build 4-panel Engine 2 Hook-Mode BnB diagnostic figure using shared MIZAN palette."""
    os.makedirs(os.path.dirname(svg_path), exist_ok=True)
    fig, axes = plt.subplots(2, 2, figsize=(11.6, 8.2), constrained_layout=True)

    c_bnb = PALETTE["best"]
    c_pure = PALETTE["challenger"]
    c_v0 = PALETTE["regime_c"]
    c_oracle = PALETTE["oracle"]
    c_cap = PALETTE["exploit"]
    c_safe = PALETTE["safe"]

    # Panel 1 (Top-Left): Net Daily Auction Profit by Regime
    ax = axes[0, 0]
    regimes = list(REGIME_LABELS.keys())
    short_labels = ["A: Elysium\nNormal", "B: -35% Flash\nCrash", "C: Unichain\nTEE", "D: Mixed-Vol\nFX/Gold"]
    x = np.arange(len(regimes))
    width = 0.25
    v0_vals = [res_v0["per_regime_daily_usd"].get(r, 0.0) for r in regimes]
    pure_vals = [res_pure["per_regime_daily_usd"].get(r, 0.0) for r in regimes]
    bnb_vals = [res_bnb["per_regime_daily_usd"].get(r, 0.0) for r in regimes]

    ax.bar(x - width, v0_vals, width * 0.9, color=c_v0,
           label=f"MIZAN v0 Greedy (${res_v0['e2_net_daily_usd']:.2f}/d)")
    ax.bar(x, pure_vals, width * 0.9, color=c_pure,
           label=f"Pure Lagrangian Dual (${res_pure['e2_net_daily_usd']:.2f}/d)")
    ax.bar(x + width, bnb_vals, width * 0.9, color=c_bnb,
           label=f"Hook-Mode BnB (${res_bnb['e2_net_daily_usd']:.2f}/d)")
    ax.set_xticks(x)
    ax.set_xticklabels(short_labels, fontsize=9.0)
    ax.set_ylabel("Net auction profit (USD/day)")
    ax.set_title("Engine 2 Net Daily Profit by Market Regime")
    ax.set_ylim(0.0, max(bnb_vals) * 1.24)
    ax.legend(fontsize=8.2, loc="upper right", frameon=True)
    ax.grid(True, axis="y", alpha=0.25)

    # Panel 2 (Top-Right): Duality-Gap Shocks where BnB beats Pure Lagrangian by > $0.01
    ax2 = axes[0, 1]
    gains = res_bnb["solver_profits"] - res_pure["solver_profits"]
    gap_idx = np.where(gains > 0.01)[0]
    order = gap_idx[np.argsort(res_bnb["solver_profits"][gap_idx])]
    k = np.arange(1, len(order) + 1)

    ax2.plot(k, res_bnb["oracle_profits"][order], color=c_oracle, lw=1.7, ls="--",
             label=f"Offline Grid Oracle (mean ${res_bnb['oracle_profits'][order].mean():.2f})")
    ax2.plot(k, res_bnb["solver_profits"][order], color=c_bnb, lw=2.0, marker="o", ms=3.2,
             label=f"Hook-Mode BnB (mean ${res_bnb['solver_profits'][order].mean():.2f})")
    ax2.plot(k, res_pure["solver_profits"][order], color=c_pure, lw=1.6, marker="s", ms=2.8, alpha=0.9,
             label=f"Pure Lagrangian Dual (mean ${res_pure['solver_profits'][order].mean():.2f})")
    ax2.plot(k, res_v0["solver_profits"][order], color=c_v0, lw=1.1, ls=":", alpha=0.85,
             label=f"MIZAN v0 Greedy (mean ${res_v0['solver_profits'][order].mean():.2f})")
    ax2.set_xlabel(f"Duality-gap shocks (n={len(order)}, sorted by BnB gross profit)")
    ax2.set_ylabel("Gross atomic arb profit (USD)")
    ax2.set_title("Duality-Gap Closure on Hard Non-Convex Hook Shocks")
    ax2.set_xlim(0.5, len(order) + 0.5)
    ax2.set_ylim(0.0, float(np.max(res_bnb["solver_profits"][order])) * 1.12)
    ax2.legend(fontsize=8.0, loc="upper left", frameon=True)
    ax2.grid(True, alpha=0.25)

    # Panel 3 (Bottom-Left): Wall-Clock Solve Latency CDF vs 1.0 ms Block-Race Cap
    ax3 = axes[1, 0]
    cdf = np.linspace(0.0, 100.0, len(res_bnb["latencies_ms"]))
    ax3.plot(np.sort(res_pure["latencies_ms"]), cdf, color=c_pure, lw=1.8, ls="-.",
             label=f"Pure Lagrangian (p95={res_pure['e2_p95_latency_ms']:.3f} ms)")
    ax3.plot(np.sort(res_bnb["latencies_ms"]), cdf, color=c_bnb, lw=2.1,
             label=f"Hook-Mode BnB (p95={res_bnb['e2_p95_latency_ms']:.3f} ms, max={np.max(res_bnb['latencies_ms']):.3f} ms)")
    ax3.plot(np.sort(res_v0["latencies_ms"]), cdf, color=c_v0, lw=1.7, ls=":",
             label=f"MIZAN v0 Greedy (p95={res_v0['e2_p95_latency_ms']:.3f} ms)")
    ax3.axvline(1.0, color=c_cap, lw=1.6, ls="--", label="Hard 1.0 ms block-race cap")
    ax3.set_xlabel("Solve latency per shock (ms)")
    ax3.set_ylabel("Cumulative shocks (%)")
    ax3.set_title("Per-Shock Solve Latency CDF (400 Dev Shocks)")
    ax3.set_xlim(0.0, 1.12)
    ax3.set_ylim(0.0, 102.0)
    ax3.legend(fontsize=8.0, loc="lower right", frameon=True)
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
            cnt + 4.0,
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
    ax4.set_ylim(0.0, max(counts) * 1.22)
    ax4.grid(True, axis="y", alpha=0.25)

    fig.suptitle(
        "Project MIZAN L1 Engine 2: Concave-Envelope + Discrete Hook-Mode Branch-and-Bound (Dev Split, 400 Shocks)",
        fontsize=11.5,
        fontweight="bold",
    )
    qualia.style(fig)
    qualia.save_figure(fig, svg_path)
    fig.savefig(png_preview_path, dpi=150, bbox_inches="tight")
    plt.close(fig)


async def main() -> None:
    # 1. Run canonical locked end-to-end evaluator (Engine 1 v0 + Engine 2 Hook-Mode BnB)
    out = evaluate_strategy_module("strategies.exp_l1_e2_mode_bnb", split="dev", verbose=True)
    metrics = out["metrics"]
    e2_bnb = out["e2_results"]

    # 2. Run controlled Engine 2 ablations & diagnostics on the exact same cached dev shocks
    shocks = get_shocks(split="dev")
    res_v0 = evaluate_engine2_solver(MizanV0Engine2(), shocks, split="dev")
    res_pure = evaluate_engine2_solver(HookModeBnBSolver(enable_bnb=False), shocks, split="dev")

    diag_solver = HookModeBnBSolver(max_nodes=256, enable_bnb=True, record_diagnostics=True)
    _ = evaluate_engine2_solver(diag_solver, shocks, split="dev")
    bnb_diags = diag_solver.diagnostics[1:]  # skip warm-up

    # Save diagnostic figure (SVG via qualia.save_figure + PNG for visual inspection)
    svg_path = "figures/l1_e2_mode_bnb_diagnostics.svg"
    png_preview_path = "figures/.l1_e2_mode_bnb_preview.png"
    make_diagnostic_figure(res_v0, res_pure, e2_bnb, bnb_diags, svg_path, png_preview_path)

    # 3. Record ONE row on canonical mizan-leaderboard and bind all 8 required task outputs
    tbl = qualia.table("mizan-leaderboard")
    row = {
        "mizan_score": float(metrics["mizan_score"]),
        "e1_net_daily_usd": float(metrics["e1_net_daily_usd"]),
        "e1_markout_bps": float(metrics["e1_markout_bps"]),
        "e2_net_daily_usd": float(metrics["e2_net_daily_usd"]),
        "e2_opt_capture_pct": float(metrics["e2_opt_capture_pct"]),
        "max_drawdown_pct": float(metrics["max_drawdown_pct"]),
        "exploit_leak_usd": float(metrics["exploit_leak_usd"]),
        "e2_p95_latency_ms": float(metrics["e2_p95_latency_ms"]),
        "layer": 1,
        "approach": APPROACH,
    }
    receipt = await tbl.write([row], row_ids=[TASK_ID])
    print("Leaderboard write receipt:", receipt)

    for col in REQUIRED_COLS:
        bind_res = await tbl.bind_output(TASK_ID, col, row_ids=[TASK_ID], columns=[col])
        print(f"Bound {col}: {bind_res}")

    # 4. Record key controlled-ablation & diagnostic scalars for claim-backed reporting
    e2_pure_lag_net_daily_usd = float(res_pure["e2_net_daily_usd"])
    e2_pure_lag_opt_capture_pct = float(res_pure["e2_opt_capture_pct"])
    e2_pure_lag_p95_ms = float(res_pure["e2_p95_latency_ms"])
    e2_bnb_mean_gross_usd = float(e2_bnb["e2_mean_gross_usd"])
    e2_bnb_max_latency_ms = float(np.max(e2_bnb["latencies_ms"]))
    e2_bnb_beat_legacy_pct = float(e2_bnb["e2_beat_legacy_pct"])
    e2_bnb_beat_oracle_count = int(np.sum(e2_bnb["solver_profits"] > e2_bnb["oracle_profits"] + 1e-4))
    e2_bnb_duality_gap_improved_count = int(np.sum(e2_bnb["solver_profits"] - res_pure["solver_profits"] > 0.01))
    e2_bnb_max_duality_gap_gain_usd = float(np.max(e2_bnb["solver_profits"] - res_pure["solver_profits"]))
    leaves_arr = np.array([d["bnb_leaves"] for d in bnb_diags], dtype=np.int64)
    e2_bnb_root_exact_count = int(np.sum(leaves_arr == 0))
    e2_bnb_p95_leaves = float(np.percentile(leaves_arr, 95))
    e2_bnb_max_leaves = int(np.max(leaves_arr))

    ablation_vars = [
        ("e2_pure_lag_net_daily_usd", "Engine 2 Pure Lagrangian Dual (no BnB) net daily profit USD on 400 dev shocks"),
        ("e2_pure_lag_opt_capture_pct", "Engine 2 Pure Lagrangian Dual (no BnB) % of exact global optimum captured on 400 dev shocks"),
        ("e2_pure_lag_p95_ms", "Engine 2 Pure Lagrangian Dual (no BnB) p95 solve latency in ms on 400 dev shocks"),
        ("e2_bnb_mean_gross_usd", "Engine 2 Hook-Mode BnB mean gross atomic arb profit USD across 400 dev shocks"),
        ("e2_bnb_max_latency_ms", "Engine 2 Hook-Mode BnB worst-case max solve latency in ms across 400 dev shocks"),
        ("e2_bnb_beat_legacy_pct", "Engine 2 Hook-Mode BnB percentage of 400 dev shocks beating legacy bot by >$0.50"),
        ("e2_bnb_beat_oracle_count", "Number of 400 dev shocks where Hook-Mode BnB continuous water-filling strictly exceeds offline grid oracle"),
        ("e2_bnb_duality_gap_improved_count", "Number of 400 dev shocks where Hook-Mode BnB beats Pure Lagrangian Dual by >$0.01"),
        ("e2_bnb_max_duality_gap_gain_usd", "Maximum per-shock gross USD gain of Hook-Mode BnB over Pure Lagrangian Dual on dev shocks"),
        ("e2_bnb_root_exact_count", "Number of 400 dev shocks solved with 0 BnB leaves (provably exact at root dual)"),
        ("e2_bnb_p95_leaves", "95th percentile BnB leaf evaluations per shock across 400 dev shocks"),
        ("e2_bnb_max_leaves", "Maximum BnB leaf evaluations on hardest shock out of 400 dev shocks"),
    ]
    claim_ids = {}
    for var_name, desc in ablation_vars:
        ev = await qualia.add_evidence(var_name, description=desc, task_id=TASK_ID)
        claim_ids[var_name] = ev.get("claim_id")
        print(f"Evidence {var_name} = {locals()[var_name]} -> {ev}")

    rem = await qualia.list_required_variables(task_id=TASK_ID)
    print("Remaining required variables:", rem)

    # Save concise JSON summary for verification
    os.makedirs("analysis", exist_ok=True)
    with open("analysis/l1_e2_mode_bnb_summary.json", "w") as f:
        json.dump({
            "metrics": metrics,
            "ablation_claims": claim_ids,
            "pure_lag": {
                "e2_net_daily_usd": e2_pure_lag_net_daily_usd,
                "e2_opt_capture_pct": e2_pure_lag_opt_capture_pct,
                "e2_p95_latency_ms": e2_pure_lag_p95_ms,
                "e2_mean_gross_usd": float(res_pure["e2_mean_gross_usd"]),
            },
            "bnb_diagnostics": {
                "mean_gross_usd": e2_bnb_mean_gross_usd,
                "max_latency_ms": e2_bnb_max_latency_ms,
                "beat_legacy_pct": e2_bnb_beat_legacy_pct,
                "beat_oracle_count": e2_bnb_beat_oracle_count,
                "duality_gap_improved_count": e2_bnb_duality_gap_improved_count,
                "max_duality_gap_gain_usd": e2_bnb_max_duality_gap_gain_usd,
                "root_exact_count": e2_bnb_root_exact_count,
                "p95_leaves": e2_bnb_p95_leaves,
                "max_leaves": e2_bnb_max_leaves,
            },
        }, f, indent=2)


if __name__ == "__main__":
    asyncio.run(main())
