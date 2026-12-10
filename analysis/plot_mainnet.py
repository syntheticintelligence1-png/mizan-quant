"""Mainnet hardening, Cancun EVM gas, and native Engine 2 latency visualization (outside locked sim/)."""
from __future__ import annotations

import numpy as np
import matplotlib.pyplot as plt
import qualia

from sim.plot_style import PALETTE


def plot_mainnet_engineering_audit(
    sec_v2: dict,
    sec_v21: dict,
    gas_items: list[tuple[str, int]],
    total_gas_label: str,
    py_lat_us: np.ndarray,
    nat_lat_us: np.ndarray,
    native_label: str = "Native -O3",
) -> plt.Figure:
    """3-panel mainnet hardening, Cancun EVM gas budget, and native Engine 2 latency figure."""
    fig, (ax1, ax2, ax3) = plt.subplots(1, 3, figsize=(13.8, 4.4), constrained_layout=True)

    # Panel A: Adversarial Thin-Book Spoof & Intra-Block Poisoning (v2 unmasked vs v2.1 hardened)
    cats = ["Tier-1 Quote\nShift (bps)", "Thin-Book Spoof\nDrain ($)", "Intra-Block\nPoison (bps)"]
    v2_vals = [sec_v2["max_tier1_shift_bps"], sec_v2["thin_book_spoof_leak_usd"], sec_v2["intra_block_shift_bps"]]
    v21_vals = [sec_v21["max_tier1_shift_bps"], sec_v21["thin_book_spoof_leak_usd"], sec_v21["intra_block_shift_bps"]]
    x = np.arange(len(cats))
    w = 0.36
    b1 = ax1.bar(x - w / 2, v2_vals, width=w, color=PALETTE["exploit"], label="MIZAN v2 (unmasked)")
    b2 = ax1.bar(x + w / 2, v21_vals, width=w, color=PALETTE["best"], label="MIZAN v2.1 (hardened)")
    for bars in (b1, b2):
        for bar in bars:
            h = bar.get_height()
            txt = f"{h:.0f}" if h >= 10 else f"{h:.2f}"
            ax1.text(bar.get_x() + bar.get_width() / 2, h + 18, txt, ha="center", va="bottom", fontsize=7.8)
    ax1.set_xticks(x)
    ax1.set_xticklabels(cats, fontsize=8.2)
    ax1.set_ylabel("Adversarial impact (bps or USD)")
    ax1.set_title("A. Mainnet Kalman Security Audit")
    ax1.set_ylim(0, max(v2_vals) * 1.18)
    ax1.legend(fontsize=7.8, loc="upper left", frameon=True)
    ax1.grid(True, axis="y", alpha=0.25)

    # Panel B: Measured Cancun EVM Hook Gas Breakdown
    labels = [it[0] for it in gas_items][::-1]
    vals = [it[1] for it in gas_items][::-1]
    y_pos = np.arange(len(labels))
    bars = ax2.barh(y_pos, vals, color=PALETTE["best"], height=0.62)
    max_v = max(vals) if vals else 1
    for bar, v in zip(bars, vals):
        ax2.text(v + max_v * 0.02, bar.get_y() + bar.get_height() / 2, f"{v:,}", va="center", ha="left", fontsize=7.8)
    ax2.set_yticks(y_pos)
    ax2.set_yticklabels(labels, fontsize=7.8)
    ax2.set_xlabel("Measured Cancun EVM gas")
    ax2.set_title(f"B. {total_gas_label}")
    ax2.set_xlim(0, max_v * 1.24)
    ax2.axvline(25000, color=PALETTE["exploit"], lw=1.2, ls=":", label="25,000 target")
    ax2.legend(fontsize=7.6, loc="lower right", frameon=True)
    ax2.grid(True, axis="x", alpha=0.25)

    # Panel C: Engine 2 Solve Latency ECDF across all 800 Dev + Holdout Shocks (log x-axis)
    sp = np.sort(py_lat_us)
    sn = np.sort(nat_lat_us)
    ecdf = np.linspace(1.0 / len(sp), 1.0, len(sp)) * 100.0
    p95_py = float(np.percentile(py_lat_us, 95))
    p95_nat = float(np.percentile(nat_lat_us, 95))
    ax3.plot(sn, ecdf, color=PALETTE["best"], lw=2.2, label=f"{native_label} (p95={p95_nat:.2f} µs)")
    ax3.plot(sp, ecdf, color=PALETTE["challenger"], lw=1.8, ls="--", label=f"Python (p95={p95_py:.1f} µs)")
    ax3.axvline(1000.0, color=PALETTE["exploit"], lw=1.4, ls=":", label="1,000 µs block-race cap")
    ax3.axhline(95.0, color=PALETTE["baseline"], lw=1.0, ls="-.", alpha=0.6)
    ax3.set_xscale("log")
    ax3.set_xlim(1.0, 2200.0)
    ax3.set_ylim(0, 102)
    ax3.set_xlabel("Solve latency per non-convex shock (µs, log scale)")
    ax3.set_ylabel("Cumulative share of 800 shocks (%)")
    ax3.set_title(f"C. Engine 2 Native Speedup ({p95_py / p95_nat:.0f}x)")
    ax3.legend(fontsize=7.6, loc="lower right", frameon=True)
    ax3.grid(True, which="both", alpha=0.22)

    qualia.style(fig)
    return fig
