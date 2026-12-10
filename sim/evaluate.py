"""Canonical Locked Evaluator for Project MIZAN (Engine 1 + Engine 2).

DO NOT MODIFY DURING HILLCLIMBING.
Evaluates any strategy module exposing:
  - build_engine1_strategy() -> Engine1Strategy
  - build_engine2_solver() -> Engine2Solver

Computes the 8 canonical leaderboard metrics across 4 late-2026 stress regimes
and 400 non-convex discontinuous hook arbitrage shocks:
  1. mizan_score          (primary, maximize)
  2. e1_net_daily_usd     (Engine 1 weighted daily alpha USD on $6k spot capital)
  3. e1_markout_bps       (Engine 1 volume-weighted 5s post-fill markout bps)
  4. e2_net_daily_usd     (Engine 2 net daily USD via 0%-fee flash accounting)
  5. e2_opt_capture_pct   (Engine 2 % of exact non-convex global optimum captured)
  6. max_drawdown_pct     (worst peak-to-trough equity drawdown % across regimes)
  7. exploit_leak_usd     (total USD drained by triangle-arb, wash-rebate, donate, SLAC)
  8. e2_p95_latency_ms    (Engine 2 95th-percentile solve latency in ms)
"""
from __future__ import annotations

import argparse
import importlib
import json
from typing import Any
import numpy as np

from sim.market_env import REGIMES, generate_regime_episode, simulate_engine1_regime
from sim.engine2_env import generate_engine2_suite, evaluate_engine2_solver


DEV_REGIME_SEEDS = {
    "A_elysium_normal": 101,
    "B_flash_crash": 102,
    "C_unichain_tee": 103,
    "D_mixed_vol_tier1": 104,
}

HOLDOUT_REGIME_SEEDS = {
    "A_elysium_normal": 201,
    "B_flash_crash": 202,
    "C_unichain_tee": 203,
    "D_mixed_vol_tier1": 204,
}

_EPISODE_CACHE: dict[tuple[str, str], dict[str, Any]] = {}
_SHOCK_CACHE: dict[str, list[Any]] = {}


def get_episodes(split: str = "dev") -> dict[str, dict[str, Any]]:
    seeds = DEV_REGIME_SEEDS if split == "dev" else HOLDOUT_REGIME_SEEDS
    out = {}
    for rname, cfg in REGIMES.items():
        key = (split, rname)
        if key not in _EPISODE_CACHE:
            _EPISODE_CACHE[key] = generate_regime_episode(cfg, seeds[rname])
        out[rname] = _EPISODE_CACHE[key]
    return out


def get_shocks(split: str = "dev") -> list[Any]:
    if split not in _SHOCK_CACHE:
        _SHOCK_CACHE[split] = generate_engine2_suite(split=split)
    return _SHOCK_CACHE[split]


def compute_mizan_score(
    e1_net_daily_usd: float,
    e2_net_daily_usd: float,
    max_drawdown_pct: float,
    exploit_leak_usd: float,
    e2_p95_latency_ms: float,
    min_daily_vol_usd: float,
) -> float:
    """Strictly monotonic risk-adjusted composite score with hard constraint penalties."""
    # Idle-quoting guard: if strategy refuses to quote (< $1,500/day organic volume), penalize
    idle_pen = max(0.0, (1500.0 - min_daily_vol_usd) / 50.0)
    dd_pen = 5.0 * max(0.0, max_drawdown_pct - 12.0)
    exploit_pen = 25.0 * exploit_leak_usd
    lat_pen = 15.0 * max(0.0, e2_p95_latency_ms - 1.0)
    return float(5.0 * e1_net_daily_usd + 1.0 * e2_net_daily_usd - dd_pen - exploit_pen - lat_pen - idle_pen)


def evaluate_strategy_module(module_path: str, split: str = "dev", verbose: bool = True) -> dict[str, Any]:
    """Run full locked Engine 1 + Engine 2 evaluation for a strategy module."""
    mod = importlib.import_module(module_path)
    episodes = get_episodes(split=split)
    shocks = get_shocks(split=split)

    # Engine 1 across all 4 regimes
    e1_results: dict[str, dict[str, Any]] = {}
    weighted_e1_daily = 0.0
    total_w = 0.0
    max_dd = 0.0
    total_exploit = 0.0
    tot_markout_num = 0.0
    tot_markout_vol = 0.0
    daily_vols = []

    for rname, ep in episodes.items():
        strat = mod.build_engine1_strategy()
        res = simulate_engine1_regime(strat, ep)
        e1_results[rname] = res
        w = float(res["daily_weight"])
        weighted_e1_daily += w * float(res["alpha_daily_usd"])
        total_w += w
        max_dd = max(max_dd, float(res["max_drawdown_pct"]))
        total_exploit += float(res["exploit_leak_usd"])
        vol = float(res["organic_vol_usd"] + res["arb_vol_usd"])
        tot_markout_num += float(res["markout_5s_bps"]) * vol
        tot_markout_vol += vol
        daily_vols.append(float(res["organic_vol_usd"]) * 4.0)

    e1_net_daily_usd = weighted_e1_daily / max(total_w, 1e-9)
    e1_markout_bps = (tot_markout_num / tot_markout_vol) if tot_markout_vol > 0 else -100.0
    min_daily_vol = float(min(daily_vols)) if daily_vols else 0.0

    # Engine 2 across all 400 non-convex shocks
    solver = mod.build_engine2_solver()
    e2_res = evaluate_engine2_solver(solver, shocks, split=split)

    mizan_score = compute_mizan_score(
        e1_net_daily_usd=e1_net_daily_usd,
        e2_net_daily_usd=float(e2_res["e2_net_daily_usd"]),
        max_drawdown_pct=max_dd,
        exploit_leak_usd=total_exploit,
        e2_p95_latency_ms=float(e2_res["e2_p95_latency_ms"]),
        min_daily_vol_usd=min_daily_vol,
    )

    metrics = {
        "mizan_score": float(mizan_score),
        "e1_net_daily_usd": float(e1_net_daily_usd),
        "e1_markout_bps": float(e1_markout_bps),
        "e2_net_daily_usd": float(e2_res["e2_net_daily_usd"]),
        "e2_opt_capture_pct": float(e2_res["e2_opt_capture_pct"]),
        "max_drawdown_pct": float(max_dd),
        "exploit_leak_usd": float(total_exploit),
        "e2_p95_latency_ms": float(e2_res["e2_p95_latency_ms"]),
    }

    if verbose:
        print(f"=== Project MIZAN Evaluation [{module_path} | split={split}] ===")
        print(f"  PRIMARY mizan_score       : {metrics['mizan_score']:+.2f}")
        print(f"  E1 net_daily_usd ($6k)    : ${metrics['e1_net_daily_usd']:+.2f}/day")
        print(f"  E1 markout_5s_bps         : {metrics['e1_markout_bps']:+.2f} bps")
        print(f"  E2 net_daily_usd (0% flash): ${metrics['e2_net_daily_usd']:+.2f}/day")
        print(f"  E2 opt_capture_pct        : {metrics['e2_opt_capture_pct']:.2f}%")
        print(f"  E2 p95_latency_ms         : {metrics['e2_p95_latency_ms']:.3f} ms (p50={e2_res['e2_p50_latency_ms']:.3f} ms)")
        print(f"  Worst max_drawdown_pct    : {metrics['max_drawdown_pct']:.2f}%")
        print(f"  Total exploit_leak_usd    : ${metrics['exploit_leak_usd']:.2f}")
        print("  --- Engine 1 Per-Regime Breakdown ---")
        for rname, r in e1_results.items():
            print(
                f"    {rname:18s} | alpha/d=${r['alpha_daily_usd']:+7.2f} | DD={r['max_drawdown_pct']:5.2f}% "
                f"(HODL {r['hodl_max_drawdown_pct']:5.2f}%) | orgVol=${r['organic_vol_usd']:8.0f} ({r['organic_fills']:4d}) "
                f"| LVR=${r['arb_lvr_loss_usd']:6.2f} ({r['arb_fills']:3d}) | mk5s={r['markout_5s_bps']:+5.2f}bp "
                f"| tri=${r['tri_arb_leak_usd']:5.2f}({r['tri_arb_hits']}) wash=${r['wash_rebate_leak_usd']:5.2f}({r['wash_rebate_hits']}) slacV={r['slac_overdraw_violations']}"
            )
        print(
            f"  --- Engine 2 Summary --- meanGross=${e2_res['e2_mean_gross_usd']:.2f} "
            f"(legacy=${e2_res['e2_legacy_mean_gross_usd']:.2f}, oracle=${e2_res['e2_oracle_mean_gross_usd']:.2f}) "
            f"| beatLegacy={e2_res['e2_beat_legacy_pct']:.1f}%"
        )

    return {
        "metrics": metrics,
        "e1_results": e1_results,
        "e2_results": e2_res,
        "min_daily_vol_usd": min_daily_vol,
    }


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--strategy", required=True, help="Python module path, e.g. strategies.baseline_mizan_v0")
    parser.add_argument("--split", default="dev", choices=["dev", "holdout"])
    parser.add_argument("--json-out", default=None)
    args = parser.parse_args()
    out = evaluate_strategy_module(args.strategy, split=args.split, verbose=True)
    if args.json_out:
        with open(args.json_out, "w") as f:
            json.dump(out["metrics"], f, indent=2)


if __name__ == "__main__":
    main()
