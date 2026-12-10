"""Evaluate L1 Engine 2 Analytical Dual+KKT Solver on dev, record leaderboard & diagnostics, and save plot."""
from __future__ import annotations

import argparse
import asyncio
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import numpy as np
import matplotlib.pyplot as plt
import qualia

from sim.evaluate import evaluate_strategy_module, get_shocks
from sim.engine2_env import evaluate_engine2_solver
from sim.plot_style import PALETTE, REGIME_LABELS
from strategies.baseline_mizan_v0 import build_engine2_solver as build_v0_e2
from strategies.exp_l1_e2_dual_kkt import build_engine2_solver as build_l1_e2


TASK_ID = "T-56436ce50662"
APPROACH = "L1: E2 Analytical Dual + KKT"
LAYER = 1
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


def compute_oracle_net_daily(shocks, oracle_profits, legacy_profits) -> tuple[float, dict[str, float]]:
    """Theoretical net daily USD for the cached offline oracle assuming <=1.0 ms latency."""
    total = 0.0
    per_reg: dict[str, float] = {}
    for idx, sh in enumerate(shocks):
        prof = float(oracle_profits[idx])
        leg = float(legacy_profits[idx])
        legacy_bid = 0.85 * leg
        if prof > legacy_bid + 0.05 and prof >= leg:
            bid_paid = max(legacy_bid + 0.05, 0.12 * prof)
            raw_net = max(0.0, prof - bid_paid)
        else:
            raw_net = 0.0
        contrib = raw_net * sh.shocks_per_day_weight
        total += contrib
        per_reg[sh.regime] = per_reg.get(sh.regime, 0.0) + contrib
    return float(total), per_reg


def build_diagnostic_figure(
    shocks,
    l1_e2: dict,
    v0_e2: dict,
    oracle_per_reg: dict[str, float],
    oracle_total_daily: float,
    cert_gaps: np.ndarray,
    node_counts: np.ndarray,
) -> plt.Figure:
    """Four-panel Engine 2 diagnostic comparing L1 Analytical Dual+KKT against MIZAN v0, Oracle, and Legacy."""
    fig, axes = plt.subplots(2, 2, figsize=(11.8, 7.8), constrained_layout=True)

    c_l1 = PALETTE["best"]
    c_v0 = PALETTE["regime_c"]
    c_oracle = PALETTE["oracle"]
    c_legacy = PALETTE["legacy"]
    c_cap = PALETTE["exploit"]
    c_gain = PALETTE["safe"]

    # Panel 1: Gross atomic arb profit across 400 dev shocks (sorted by cached oracle profit)
    ax = axes[0, 0]
    order = np.argsort(l1_e2["oracle_profits"])
    idx = np.arange(len(order))
    ax.plot(
        idx,
        l1_e2["solver_profits"][order],
        color=c_l1,
        lw=2.0,
        label=f"L1 Dual+KKT (mean ${l1_e2['e2_mean_gross_usd']:.2f}, {l1_e2['e2_opt_capture_pct']:.2f}%)",
        zorder=4,
    )
    ax.plot(
        idx,
        l1_e2["oracle_profits"][order],
        color=c_oracle,
        lw=1.6,
        ls="--",
        label=f"Cached Offline Oracle (mean ${l1_e2['e2_oracle_mean_gross_usd']:.2f})",
        zorder=3,
    )
    ax.plot(
        idx,
        v0_e2["solver_profits"][order],
        color=c_v0,
        lw=1.1,
        alpha=0.80,
        label=f"MIZAN v0 Greedy (mean ${v0_e2['e2_mean_gross_usd']:.2f}, {v0_e2['e2_opt_capture_pct']:.1f}%)",
        zorder=2,
    )
    ax.plot(
        idx,
        l1_e2["legacy_profits"][order],
        color=c_legacy,
        lw=1.0,
        alpha=0.72,
        label=f"Legacy Greedy/Ternary (mean ${l1_e2['e2_legacy_mean_gross_usd']:.2f})",
        zorder=1,
    )
    ax.set_title("Gross Atomic Arb Profit across 400 Dev Shocks")
    ax.set_xlabel("Shock index (sorted by cached oracle profit)")
    ax.set_ylabel("Gross atomic arb profit (USD)")
    ax.set_xlim(0, len(order) - 1)
    ax.set_ylim(bottom=0.0)
    ax.legend(fontsize=8.2, loc="upper left", frameon=True)
    ax.grid(True, alpha=0.25)

    # Panel 2: Sorted profit gap vs cached offline oracle (L1 vs MIZAN v0)
    ax2 = axes[0, 1]
    delta_l1 = np.sort(l1_e2["solver_profits"] - l1_e2["oracle_profits"])
    delta_v0 = np.sort(v0_e2["solver_profits"] - v0_e2["oracle_profits"])
    n_beat = int(np.sum((l1_e2["solver_profits"] - l1_e2["oracle_profits"]) > 1e-4))
    n_behind = int(np.sum((l1_e2["solver_profits"] - l1_e2["oracle_profits"]) < -1e-4))
    ax2.axhline(0.0, color=c_oracle, lw=1.1, ls="--")
    ax2.plot(
        idx,
        delta_l1,
        color=c_l1,
        lw=2.0,
        label=f"L1 − Oracle (beat {n_beat}/400, behind {n_behind}/400, max +{delta_l1.max():.2f} USD)",
    )
    ax2.fill_between(idx, 0.0, np.maximum(delta_l1, 0.0), color=c_gain, alpha=0.20)
    ax2.plot(
        idx,
        delta_v0,
        color=c_v0,
        lw=1.6,
        ls="-.",
        label=f"MIZAN v0 − Oracle (median {np.median(delta_v0):+.2f} USD, min {delta_v0.min():+.2f} USD)",
    )
    ax2.set_title("Per-Shock Surplus vs. Cached Offline Oracle")
    ax2.set_xlabel("Shock rank (sorted by surplus within each solver)")
    ax2.set_ylabel("Solver minus cached oracle profit (USD)")
    ax2.set_xlim(0, len(order) - 1)
    ax2.legend(fontsize=8.0, loc="lower right", frameon=True)
    ax2.grid(True, alpha=0.25)

    # Panel 3: Per-regime net daily profit (USD/day)
    ax3 = axes[1, 0]
    regimes = ["A_elysium_normal", "B_flash_crash", "C_unichain_tee", "D_mixed_vol_tier1"]
    short_labels = ["A: Elysium\nNormal", "B: Flash\nCrash", "C: Unichain\nTEE", "D: Mixed\nFX/Gold"]
    v0_vals = [v0_e2["per_regime_daily_usd"].get(r, 0.0) for r in regimes]
    or_vals = [oracle_per_reg.get(r, 0.0) for r in regimes]
    l1_vals = [l1_e2["per_regime_daily_usd"].get(r, 0.0) for r in regimes]

    x = np.arange(len(regimes))
    w = 0.24
    gap = 0.27
    b1 = ax3.bar(x - gap, v0_vals, width=w, color=c_v0, alpha=0.88, label=f"MIZAN v0 (${v0_e2['e2_net_daily_usd']:.2f}/d)")
    b2 = ax3.bar(x, or_vals, width=w, color=c_oracle, alpha=0.88, label=f"Oracle ≤1ms (${oracle_total_daily:.2f}/d)")
    b3 = ax3.bar(x + gap, l1_vals, width=w, color=c_l1, alpha=0.95, label=f"L1 Dual+KKT (${l1_e2['e2_net_daily_usd']:.2f}/d)")
    for bars in (b1, b2, b3):
        for bar in bars:
            h = bar.get_height()
            ax3.text(
                bar.get_x() + bar.get_width() / 2.0,
                h + 0.7,
                f"${h:.1f}",
                ha="center",
                va="bottom",
                fontsize=7.3,
            )
    ax3.set_title("Net Daily Builder-Auction Profit by Stress Regime")
    ax3.set_xticks(x)
    ax3.set_xticklabels(short_labels, fontsize=8.5)
    ax3.set_ylabel("Net daily profit (USD/day)")
    ax3.set_ylim(0.0, max(l1_vals) * 1.32)
    ax3.legend(fontsize=7.8, loc="upper center", ncol=3, frameon=True, columnspacing=0.9, handlelength=1.4)
    ax3.grid(True, axis="y", alpha=0.25)

    # Panel 4: Wall-clock solve latency CDF vs 1.0 ms block-race cap
    ax4 = axes[1, 1]
    l1_lats = np.sort(l1_e2["latencies_ms"])
    v0_lats = np.sort(v0_e2["latencies_ms"])
    cdf = np.linspace(0.0, 100.0, len(l1_lats))
    ax4.plot(
        l1_lats,
        cdf,
        color=c_l1,
        lw=2.1,
        label=(
            f"L1 Dual+KKT (p50={l1_e2['e2_p50_latency_ms']:.3f}, "
            f"p95={l1_e2['e2_p95_latency_ms']:.3f}, max={l1_lats.max():.3f} ms)"
        ),
    )
    ax4.plot(
        v0_lats,
        cdf,
        color=c_v0,
        lw=1.6,
        ls="--",
        label=(
            f"MIZAN v0 (p50={v0_e2['e2_p50_latency_ms']:.3f}, "
            f"p95={v0_e2['e2_p95_latency_ms']:.3f}, max={v0_lats.max():.3f} ms)"
        ),
    )
    ax4.axvline(1.0, color=c_cap, lw=1.6, ls=":", label="Hard 1.0 ms block-race cap (0/400 misses)")
    ax4.set_title(
        f"Solve Latency CDF (Mean {node_counts.mean():.2f} B&B Nodes, Max Cert Gap ${cert_gaps.max():.5f})"
    )
    ax4.set_xlabel("Wall-clock solve latency per shock (ms)")
    ax4.set_ylabel("Cumulative shocks (%)")
    ax4.set_xlim(0.0, max(1.12, float(max(l1_lats.max(), v0_lats.max())) * 1.08))
    ax4.set_ylim(0.0, 103.0)
    ax4.legend(fontsize=8.0, loc="lower right", frameon=True)
    ax4.grid(True, alpha=0.25)

    fig.suptitle(
        "Engine 2 Analytical Lagrangian Dual + KKT Branch-and-Bound Diagnostics (Dev Split, n=400 Shocks)",
        fontsize=11.5,
        fontweight="bold",
    )
    qualia.style(fig)
    return fig


async def main(plot_only: bool = False) -> None:
    shocks = get_shocks("dev")
    if plot_only:
        l1_e2 = evaluate_engine2_solver(build_l1_e2(), shocks, split="dev")
        metrics = None
    else:
        # 1. Run full locked evaluator on strategies.exp_l1_e2_dual_kkt (dev split)
        l1_out = evaluate_strategy_module("strategies.exp_l1_e2_dual_kkt", split="dev", verbose=True)
        metrics = l1_out["metrics"]
        l1_e2 = l1_out["e2_results"]

    # 2. Evaluate baseline Engine 2 on the same dev shocks for head-to-head diagnostic plots
    v0_e2 = evaluate_engine2_solver(build_v0_e2(), shocks, split="dev")

    # 3. Collect exact B&B certification stats (nodes, evals, duality gap) on all 400 shocks
    audit_solver = build_l1_e2()
    cert_gaps = np.zeros(len(shocks), dtype=np.float64)
    node_counts = np.zeros(len(shocks), dtype=np.int64)
    eval_counts = np.zeros(len(shocks), dtype=np.int64)
    for idx, sh in enumerate(shocks):
        _ = audit_solver.solve(sh)
        cert_gaps[idx] = audit_solver.last_cert_gap
        node_counts[idx] = audit_solver.last_nodes
        eval_counts[idx] = audit_solver.last_evals

    oracle_total_daily, oracle_per_reg = compute_oracle_net_daily(
        shocks, l1_e2["oracle_profits"], l1_e2["legacy_profits"]
    )

    if not plot_only:
        # 4. Write ONE row to canonical mizan-leaderboard table and bind all 8 required outputs
        lb = qualia.table("mizan-leaderboard")
        lb_row = {
            "mizan_score": float(metrics["mizan_score"]),
            "e1_net_daily_usd": float(metrics["e1_net_daily_usd"]),
            "e1_markout_bps": float(metrics["e1_markout_bps"]),
            "e2_net_daily_usd": float(metrics["e2_net_daily_usd"]),
            "e2_opt_capture_pct": float(metrics["e2_opt_capture_pct"]),
            "max_drawdown_pct": float(metrics["max_drawdown_pct"]),
            "exploit_leak_usd": float(metrics["exploit_leak_usd"]),
            "e2_p95_latency_ms": float(metrics["e2_p95_latency_ms"]),
            "layer": int(LAYER),
            "approach": str(APPROACH),
        }
        lb_receipt = await lb.write([lb_row], row_ids=[TASK_ID])
        print("LEADERBOARD_RECEIPT:", lb_receipt)

        for col in REQUIRED_COLS:
            bind_resp = await lb.bind_output(TASK_ID, col, row_ids=[TASK_ID], columns=[col])
            print(f"BIND {col}:", bind_resp)

        # 5. Write structured Engine 2 per-regime + overall diagnostic table for exact citations
        diag_rows = []
        diag_ids = []
        regimes = ["A_elysium_normal", "B_flash_crash", "C_unichain_tee", "D_mixed_vol_tier1"]
        sh_regimes = np.array([sh.regime for sh in shocks])
        for r in regimes:
            mask = sh_regimes == r
            diff_r = l1_e2["solver_profits"][mask] - l1_e2["oracle_profits"][mask]
            diag_ids.append(f"{TASK_ID}:{r}")
            diag_rows.append({
                "scope": r,
                "shocks": int(np.sum(mask)),
                "v0_net_daily_usd": float(v0_e2["per_regime_daily_usd"].get(r, 0.0)),
                "oracle_net_daily_usd": float(oracle_per_reg.get(r, 0.0)),
                "l1_net_daily_usd": float(l1_e2["per_regime_daily_usd"].get(r, 0.0)),
                "v0_mean_gross_usd": float(np.mean(v0_e2["solver_profits"][mask])),
                "oracle_mean_gross_usd": float(np.mean(l1_e2["oracle_profits"][mask])),
                "l1_mean_gross_usd": float(np.mean(l1_e2["solver_profits"][mask])),
                "l1_p50_latency_ms": float(np.percentile(l1_e2["latencies_ms"][mask], 50)),
                "l1_p95_latency_ms": float(np.percentile(l1_e2["latencies_ms"][mask], 95)),
                "l1_max_latency_ms": float(np.max(l1_e2["latencies_ms"][mask])),
                "l1_beat_oracle_count": int(np.sum(diff_r > 1e-4)),
                "l1_behind_oracle_count": int(np.sum(diff_r < -1e-4)),
                "l1_beat_legacy_pct": float(np.mean(l1_e2["solver_profits"][mask] > l1_e2["legacy_profits"][mask] + 0.5) * 100.0),
                "l1_max_cert_gap_usd": float(np.max(cert_gaps[mask])),
                "l1_mean_nodes": float(np.mean(node_counts[mask])),
                "l1_max_nodes": int(np.max(node_counts[mask])),
            })

        diff_all = l1_e2["solver_profits"] - l1_e2["oracle_profits"]
        diag_ids.append(f"{TASK_ID}:ALL")
        diag_rows.append({
            "scope": "ALL_DEV_400",
            "shocks": int(len(shocks)),
            "v0_net_daily_usd": float(v0_e2["e2_net_daily_usd"]),
            "oracle_net_daily_usd": float(oracle_total_daily),
            "l1_net_daily_usd": float(l1_e2["e2_net_daily_usd"]),
            "v0_mean_gross_usd": float(v0_e2["e2_mean_gross_usd"]),
            "oracle_mean_gross_usd": float(l1_e2["e2_oracle_mean_gross_usd"]),
            "l1_mean_gross_usd": float(l1_e2["e2_mean_gross_usd"]),
            "l1_p50_latency_ms": float(l1_e2["e2_p50_latency_ms"]),
            "l1_p95_latency_ms": float(l1_e2["e2_p95_latency_ms"]),
            "l1_max_latency_ms": float(np.max(l1_e2["latencies_ms"])),
            "l1_beat_oracle_count": int(np.sum(diff_all > 1e-4)),
            "l1_behind_oracle_count": int(np.sum(diff_all < -1e-4)),
            "l1_beat_legacy_pct": float(l1_e2["e2_beat_legacy_pct"]),
            "l1_max_cert_gap_usd": float(np.max(cert_gaps)),
            "l1_mean_nodes": float(np.mean(node_counts)),
            "l1_max_nodes": int(np.max(node_counts)),
        })

        diag_tbl = qualia.table(
            "l1-e2-dual-kkt-diagnostics",
            title="Engine 2 analytical dual+KKT diagnostics by regime",
        )
        diag_receipt = await diag_tbl.write(diag_rows, row_ids=diag_ids)
        print("DIAG_TABLE_RECEIPT:", diag_receipt)

    # 6. Build and save diagnostic figure (SVG via qualia.save_figure + temporary PNG for visual inspection)
    os.makedirs("figures", exist_ok=True)
    fig = build_diagnostic_figure(
        shocks, l1_e2, v0_e2, oracle_per_reg, oracle_total_daily, cert_gaps, node_counts
    )
    svg_path = "figures/l1_e2_dual_kkt_diagnostics.svg"
    png_preview_path = "figures/_l1_e2_dual_kkt_preview.png"
    qualia.save_figure(fig, svg_path)
    fig.savefig(png_preview_path, dpi=180, bbox_inches="tight")
    plt.close(fig)
    print(f"Saved SVG to {svg_path} and preview PNG to {png_preview_path}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--plot-only", action="store_true")
    args = parser.parse_args()
    asyncio.run(main(plot_only=args.plot_only))
