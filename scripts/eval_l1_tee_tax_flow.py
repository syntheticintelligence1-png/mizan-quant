"""Canonical dev evaluation, leaderboard recording, and diagnostic figure for L1 strategy.

Evaluates `strategies.exp_l1_tee_tax_flow` via `sim.evaluate.evaluate_strategy_module`,
writes ONE row to `qualia.table('mizan-leaderboard')` with `row_ids=[TASK_ID]`,
binds all 8 required task outputs, and generates a two-panel diagnostic figure
following `sim/plot_style.py`.
"""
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

from sim.evaluate import evaluate_strategy_module
from sim.plot_style import PALETTE, REGIME_LABELS


TASK_ID = "T-8fe04710ab12"
APPROACH_NAME = "L1: Slot-Aware MEV-Tax + Vol-Calibrated MM"
REQUIRED_OUTPUTS = [
    "mizan_score",
    "e1_net_daily_usd",
    "e1_markout_bps",
    "e2_net_daily_usd",
    "e2_opt_capture_pct",
    "max_drawdown_pct",
    "exploit_leak_usd",
    "e2_p95_latency_ms",
]


def plot_l1_diagnostics(l1_out: dict, v0_markouts: dict[str, float]) -> plt.Figure:
    """Two-panel diagnostic: L1 Equity vs HODL trajectories and per-regime 5s markout vs MIZAN v0."""
    fig, axes = plt.subplots(1, 2, figsize=(11.8, 4.6), constrained_layout=True)

    regime_order = [
        "A_elysium_normal",
        "B_flash_crash",
        "C_unichain_tee",
        "D_mixed_vol_tier1",
    ]
    color_map = {
        "A_elysium_normal": PALETTE["regime_a"],
        "B_flash_crash": PALETTE["regime_b"],
        "C_unichain_tee": PALETTE["regime_c"],
        "D_mixed_vol_tier1": PALETTE["regime_d"],
    }

    # Panel 1: Equity curves vs Passive HODL (dashed) across all 4 regimes
    ax = axes[0]
    for rname in regime_order:
        r = l1_out["e1_results"][rname]
        hrs = r["t_s"] / 3600.0
        col = color_map[rname]
        ax.plot(hrs, r["equity_curve"], color=col, lw=2.0, label=REGIME_LABELS[rname])
        ax.plot(hrs, r["hodl_curve"], color=col, lw=1.1, ls="--", alpha=0.55)
    ax.axhline(6000.0, color=PALETTE["baseline"], lw=0.9, ls=":")
    ax.set_title("L1 Spot Equity vs. Passive HODL (dashed) across 4 Regimes")
    ax.set_xlabel("Elapsed simulation time (hours)")
    ax.set_ylabel("Spot portfolio equity (USD)")
    ax.set_xlim(0.0, 6.0)
    ax.set_ylim(3800.0, 6800.0)
    ax.legend(fontsize=8.2, loc="lower left", frameon=True)
    ax.grid(True, alpha=0.25)

    # Panel 2: Per-regime 5s post-fill markout (bps) — L1 vs MIZAN v0 baseline
    ax2 = axes[1]
    y_pos = np.arange(len(regime_order))
    height = 0.34
    l1_vals = [float(l1_out["e1_results"][rn]["markout_5s_bps"]) for rn in regime_order]
    v0_vals = [float(v0_markouts[rn]) for rn in regime_order]
    labels = [REGIME_LABELS[rn] for rn in regime_order]

    bars_v0 = ax2.barh(y_pos + height / 2, v0_vals, height=height, color=PALETTE["baseline"], label="MIZAN v0 (baseline)")
    bars_l1 = ax2.barh(y_pos - height / 2, l1_vals, height=height, color=PALETTE["best"], label="L1 Slot-Aware + Vol-Calibrated")

    ax2.axvline(0.0, color="#111827", lw=0.9)
    ax2.axvline(3.0, color=PALETTE["safe"], lw=1.3, ls="--", label="+3.0 bps target")

    for bar, val in zip(bars_v0, v0_vals):
        ax2.text(
            val - 0.8,
            bar.get_y() + bar.get_height() / 2,
            f"{val:+.1f}",
            va="center",
            ha="right",
            fontsize=8.2,
            color="#374151",
        )
    for bar, val in zip(bars_l1, l1_vals):
        ax2.text(
            val + 0.6,
            bar.get_y() + bar.get_height() / 2,
            f"{val:+.2f}",
            va="center",
            ha="left",
            fontsize=8.2,
            fontweight="bold",
            color="#1E3A8A",
        )

    ax2.set_yticks(y_pos)
    ax2.set_yticklabels(labels, fontsize=8.8)
    ax2.invert_yaxis()
    ax2.set_xlim(-32.5, 11.5)
    ax2.set_xlabel("Volume-weighted 5s post-fill markout (bps)")
    ax2.set_title("5s Post-Fill Markout by Regime: L1 vs. MIZAN v0")
    ax2.legend(fontsize=8.0, loc="lower left", frameon=True)
    ax2.grid(True, axis="x", alpha=0.25)

    qualia.style(fig)
    return fig


async def main() -> None:
    # 1. Run canonical locked dev evaluation
    out = evaluate_strategy_module("strategies.exp_l1_tee_tax_flow", split="dev", verbose=True)
    metrics = out["metrics"]

    # Also capture v0 baseline markouts directly from canonical evaluator for fair Panel 2 comparison
    v0_out = evaluate_strategy_module("strategies.baseline_mizan_v0", split="dev", verbose=False)
    v0_markouts = {rn: float(r["markout_5s_bps"]) for rn, r in v0_out["e1_results"].items()}

    # 2. Write ONE row to mizan-leaderboard and bind all 8 required task outputs
    table = qualia.table("mizan-leaderboard")
    record = {
        "mizan_score": float(metrics["mizan_score"]),
        "e1_net_daily_usd": float(metrics["e1_net_daily_usd"]),
        "e1_markout_bps": float(metrics["e1_markout_bps"]),
        "e2_net_daily_usd": float(metrics["e2_net_daily_usd"]),
        "e2_opt_capture_pct": float(metrics["e2_opt_capture_pct"]),
        "max_drawdown_pct": float(metrics["max_drawdown_pct"]),
        "exploit_leak_usd": float(metrics["exploit_leak_usd"]),
        "e2_p95_latency_ms": float(metrics["e2_p95_latency_ms"]),
        "layer": 1,
        "approach": APPROACH_NAME,
    }
    receipt = await table.write([record], row_ids=[TASK_ID])
    await table.flush()
    print("\nLeaderboard write receipt:", json.dumps(receipt, default=str))

    for col in REQUIRED_OUTPUTS:
        bind_res = await table.bind_output(TASK_ID, col, row_ids=[TASK_ID], columns=[col])
        print(f"Bound {col}: {bind_res}")

    outputs = await qualia.get_outputs(TASK_ID)
    print("\nVerified bound task outputs:", json.dumps(outputs, default=str))

    # 3. Generate and save diagnostic figure (SVG + temporary PNG for visual inspection)
    os.makedirs("figures", exist_ok=True)
    fig = plot_l1_diagnostics(out, v0_markouts)
    svg_path = "figures/l1_tee_tax_flow_diagnostics.svg"
    preview_png = "figures/_tmp_l1_preview.png"
    qualia.save_figure(fig, svg_path)
    fig.savefig(preview_png, dpi=180, bbox_inches="tight")
    plt.close(fig)
    print(f"\nSaved figure to {svg_path} (preview at {preview_png})")


if __name__ == "__main__":
    asyncio.run(main())
