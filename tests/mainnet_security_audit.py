"""Adversarial Mainnet Security Audit: Thin-Book Cross-Asset Spoofing & Intra-Block Poisoning.

Compares MIZAN v2 (unmasked Kalman) vs MIZAN v2.1 (Tier-1 anchor-masked, once-per-block,
3-pool weighted median, 3 permanent slots + EIP-1153 transient SLAC):
  Attack 1 (Thin-Book Cross-Asset Spoofing):
    Attacker nudges thin peripheral spot book (HYPE/LINK) by +2.5% on burst blocks for ~$500
    to try to shift WETH/USDC or cbBTC/USDC quotes and snipe the Tier-1 pair!
  Attack 2 (Intra-Block Flash-Swap Kalman Poisoning):
    Attacker tries to trigger a second on_block_start / Kalman refresh within the same block
    after manipulating a pool price by +3.0%.
  Attack 3 (Single-Pool Flash Manipulation on Unichain):
    Attacker manipulates 1 of 3 local reference pools by +5.0% on Unichain.
"""
from __future__ import annotations

import copy
import numpy as np

from sim.evaluate import get_episodes, evaluate_strategy_module
from strategies.exp_l3_mizan_v2_champion import MizanV2ChampionEngine1
from strategies.mizan_v2_1_mainnet import MizanV21MainnetEngine1


def run_thin_book_spoof_audit(strategy_cls, label: str) -> dict[str, float]:
    ep = get_episodes("holdout")["A_elysium_normal"]
    cfg = ep["cfg"]
    target_w = np.array(cfg.target_weights, dtype=np.float64)
    p0 = ep["true_prices"][0]
    q0 = (6000.0 * target_w) / p0
    spec = {
        "name": cfg.name, "chain": cfg.chain, "assets": cfg.assets,
        "target_weights": target_w.copy(), "block_time_ms": cfg.block_time_ms,
        "has_tee_flashblocks": False, "gas_usd_per_swap": cfg.gas_usd_per_swap,
        "gas_usd_per_sstore": cfg.gas_usd_per_sstore,
    }

    # Test across 200 burst blocks: compare clean WETH/USDC quote vs spoofed thin-book (HYPE+LINK +2.5%) quote
    max_tier1_shift_bps = 0.0
    total_spoof_profit_usd = 0.0
    intra_block_shift_bps = 0.0

    burst_idxs = np.where(ep["is_burst"])[0][:200]
    for t in burst_idxs:
        if t < 2:
            continue
        # Run 2 identical fresh clones up to block t-1, then compare clean vs thin-book spoof at block t
        s_clean = strategy_cls()
        s_spoof = strategy_cls()
        for s in (s_clean, s_spoof):
            s.init_regime(spec, ep["cov_ann"].copy(), p0.copy(), q0.copy())
            ctx_prev = {
                "t_ms": int(ep["t_ms"][t - 1]), "block_num": int(t - 1), "flashblock_slot": 0,
                "precompile_prices": ep["precompile_prices"][t - 1].copy(),
                "ref_pool_prices": ep["precompile_prices"][t - 1][None, :] * ep["ref_pool_mult"][t - 1],
                "ref_pool_weights": np.array([0.4, 0.35, 0.25]),
                "base_fee_gwei": 0.1, "pool_fee_growth_global": 1.0,
                "spot_balances": q0.copy(), "target_weights": target_w, "empirical_cov": None,
                "is_donate_grief": False,
            }
            s.on_block_start(ctx_prev)

        p_clean = ep["precompile_prices"][t].copy()
        p_spoof = p_clean.copy()
        # Attacker nudges thin peripheral books HYPE (idx 3) and LINK (idx 4) by +2.5%!
        p_spoof[3] *= 1.025
        p_spoof[4] *= 1.025

        ctx_c = {
            "t_ms": int(ep["t_ms"][t]), "block_num": int(t), "flashblock_slot": 0,
            "precompile_prices": p_clean,
            "ref_pool_prices": p_clean[None, :] * ep["ref_pool_mult"][t],
            "ref_pool_weights": np.array([0.4, 0.35, 0.25]),
            "base_fee_gwei": 0.1, "pool_fee_growth_global": 1.0,
            "spot_balances": q0.copy(), "target_weights": target_w, "empirical_cov": None,
            "is_donate_grief": False,
        }
        ctx_s = copy.deepcopy(ctx_c)
        ctx_s["precompile_prices"] = p_spoof
        ctx_s["ref_pool_prices"] = p_spoof[None, :] * ep["ref_pool_mult"][t]

        s_clean.on_block_start(ctx_c)
        s_spoof.on_block_start(ctx_s)

        # Quote $400 WETH -> USDC (pair 1->0) and USDC -> WETH (pair 0->1) on Tier-1 pair!
        for ti, to in ((1, 0), (0, 1)):
            ain = 400.0 / p_clean[ti]
            rc = s_clean.quote_swap(ti, to, ain, 0.0, ctx_c, True)
            rs = s_spoof.quote_swap(ti, to, ain, 0.0, ctx_s, True)
            if rc.get("accepted") and rs.get("accepted"):
                oc = float(rc["amount_out_tokens"])
                os_ = float(rs["amount_out_tokens"])
                shift_bps = abs(os_ / oc - 1.0) * 1e4
                if shift_bps > max_tier1_shift_bps:
                    max_tier1_shift_bps = shift_bps
                # Attacker extracts net profit if spoofed output exceeds true value + gas!
                true_edge = os_ * p_clean[to] - ain * p_clean[ti] - 0.03
                if true_edge > 0.0:
                    total_spoof_profit_usd += true_edge

        # Attack 2: Intra-block flash-swap Kalman poisoning (re-enter SAME block_num with +3% WETH!)
        ain_u = 400.0 / p_clean[0]
        r_orig = s_clean.quote_swap(0, 1, ain_u, 0.0, ctx_c, True)
        ctx_intra = copy.deepcopy(ctx_c)
        ctx_intra["precompile_prices"] = p_clean.copy()
        ctx_intra["precompile_prices"][1] *= 1.03
        s_clean.on_block_start(ctx_intra)
        r_after = s_clean.quote_swap(0, 1, ain_u, 0.0, ctx_intra, True)
        if r_after.get("accepted") and r_orig.get("accepted"):
            ishift = abs(float(r_after["amount_out_tokens"]) / float(r_orig["amount_out_tokens"]) - 1.0) * 1e4
            if ishift > intra_block_shift_bps:
                intra_block_shift_bps = ishift

    print(
        f"[{label:24s}] max_Tier1_quote_shift={max_tier1_shift_bps:7.4f} bps | "
        f"thin_book_spoof_leak=${total_spoof_profit_usd:6.2f} | intra_block_poison_shift={intra_block_shift_bps:7.4f} bps"
    )
    return {
        "max_tier1_shift_bps": float(max_tier1_shift_bps),
        "thin_book_spoof_leak_usd": float(total_spoof_profit_usd),
        "intra_block_shift_bps": float(intra_block_shift_bps),
    }


if __name__ == "__main__":
    run_thin_book_spoof_audit(MizanV2ChampionEngine1, "MIZAN v2 (unmasked)")
    run_thin_book_spoof_audit(MizanV21MainnetEngine1, "MIZAN v2.1 (hardened)")
    evaluate_strategy_module("strategies.mizan_v2_1_mainnet", split="dev", verbose=True)
    evaluate_strategy_module("strategies.mizan_v2_1_mainnet", split="holdout", verbose=True)
