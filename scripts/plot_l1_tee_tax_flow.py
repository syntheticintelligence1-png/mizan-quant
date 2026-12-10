"""Generate two-panel diagnostic figure for L1 Slot-Aware MEV-Tax + Vol-Calibrated MM."""
from __future__ import annotations

import os
import sys

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import numpy as np
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import qualia

from sim.evaluate import get_episodes
from sim.market_env import simulate_engine1_regime
from sim.plot_style import PALETTE, REGIME_LABELS
from strategies.exp_l1_tee_tax_flow import build_engine1_strategy as build_l1
from strategies.baseline_mizan_v0 import build_engine1_strategy as build_v0


def build_figure(l1_res: dict, v0_res: dict) -> plt.Figure:
    fig, axes = plt.subplots(1, 2, figsize=(12.0, 4.9), constrained_layout=True)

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

    # Panel 1: Spot equity trajectories vs passive HODL (dashed) across 4 dev regimes
    ax = axes[0]
    for rname in regime_order:
        r = l1_res[rname]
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
    ax.legend(fontsize=8.3, loc="lower left", frameon=True)
    ax.grid(True, alpha=0.25)

    # Panel 2: Per-regime 5s post-fill markout (bps) — L1 vs MIZAN v0 baseline
    ax2 = axes[1]
    y_pos = np.arange(len(regime_order))
    height = 0.30
    offset = 0.20  # clear gap between grouped bars
    l1_vals = [float(l1_res[rn]["markout_5s_bps"]) for rn in regime_order]
    v0_vals = [float(v0_res[rn]["markout_5s_bps"]) for rn in regime_order]
    labels = [REGIME_LABELS[rn] for rn in regime_order]

    bars_l1 = ax2.barh(y_pos - offset, l1_vals, height=height, color=PALETTE["best"], label="L1 Slot-Aware + Vol-Calibrated")
    bars_v0 = ax2.barh(y_pos + offset, v0_vals, height=height, color=PALETTE["baseline"], label="MIZAN v0 (baseline)")

    ax2.axvline(0.0, color="#111827", lw=0.9)
    ax2.axvline(3.0, color=PALETTE["safe"], lw=1.4, ls="--", label="+3.0 bps target")

    for bar, val in zip(bars_v0, v0_vals):
        ax2.text(
            val - 0.7,
            bar.get_y() + bar.get_height() / 2,
            f"{val:+.1f}",
            va="center",
            ha="right",
            fontsize=8.3,
            color="#374151",
        )
    for bar, val in zip(bars_l1, l1_vals):
        ax2.text(
            val + 0.6,
            bar.get_y() + bar.get_height() / 2,
            f"{val:+.2f}",
            va="center",
            ha="left",
            fontsize=8.3,
            fontweight="bold",
            color="#1E3A8A",
        )

    ax2.set_yticks(y_pos)
    ax2.set_yticklabels(labels, fontsize=8.8)
    ax2.invert_yaxis()
    ax2.set_xlim(-32.5, 11.5)
    ax2.set_xlabel("Volume-weighted 5s post-fill markout (bps)")
    ax2.set_title("5s Post-Fill Markout by Regime: L1 vs. MIZAN v0")
    ax2.legend(
        fontsize=8.0,
        loc="upper center",
        bbox_to_anchor=(0.48, -0.15),
        ncol=2,
        frameon=True,
    )
    ax2.grid(True, axis="x", alpha=0.25)

    qualia.style(fig)
    return fig


def main() -> None:
    eps = get_episodes(split="dev")
    l1_res = {rn: simulate_engine1_regime(build_l1(), ep) for rn, ep in eps.items()}
    v0_res = {rn: simulate_engine1_regime(build_v0(), ep) for rn, ep in eps.items()}

    os.makedirs("figures", exist_ok=True)
    fig = build_figure(l1_res, v0_res)
    svg_path = "figures/l1_tee_tax_flow_diagnostics.svg"
    preview_png = "figures/_tmp_l1_preview.png"
    qualia.save_figure(fig, svg_path)
    fig.savefig(preview_png, dpi=180, bbox_inches="tight")
    plt.close(fig)
    print(f"Saved polished figure to {svg_path}")


if __name__ == "__main__":
    main()
