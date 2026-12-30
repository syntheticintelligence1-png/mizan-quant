"""Audit B: Honest HyperCore Pure-Spot CLOB Tier-0 Maker Truth Test (Hardcoded +4.0 bps/side = 8.0 bps RT Fee).

Checks ALL live HyperCore Spot markets via `spotMetaAndAssetCtxs`:
  1. Lists real 24h volume, live BBO spread (bps), and whether spread clears the REAL Tier-0
     HyperCore Spot round-trip maker fee (+4.0 bps/side = 8.0 bps RT, or 7.68 bps w/ 4% referral).
  2. Tracks 2 minutes of live orderbook + real executed trades (`recentTrades`) on BOTH:
     - Top majors (HYPE, UETH, UBTC, USOL)
     - Top widest-spread liquid mid-cap spot pairs (24h vol >= $100k, spread >= 8 bps)
  3. Measures REAL taker fill flow, passive 5s & 30s adverse-selection markout, AND net $/day on $6,000
     pure-spot capital AFTER paying the true +4.0 bps/side (+8.0 bps RT) Tier-0 Spot maker fee!
"""
from __future__ import annotations

import json
import time
import urllib.request
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any

import numpy as np

HL_API = "https://api.hyperliquid.xyz/info"
TIER0_MAKER_FEE_BPS = 4.0      # Official HyperCore Spot Tier-0 (<$5M 14d vol): +4.0 bps/side = 8.0 bps RT!
TIER0_REF_FEE_BPS = 3.84       # With 4% referral discount: 3.84 bps/side = 7.68 bps RT


def post(payload: Any, timeout: float = 10.0) -> Any:
    req = urllib.request.Request(
        HL_API,
        data=json.dumps(payload).encode(),
        headers={"Content-Type": "application/json", "User-Agent": "mizan-hl-audit/1.0"},
    )
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode())


def main() -> None:
    meta, ctxs = post({"type": "spotMetaAndAssetCtxs"})
    tok_by_idx = {t["index"]: t["name"] for t in meta["tokens"]}
    uni = meta["universe"]

    # Build full HyperCore Spot census
    markets = []
    for u, ctx in zip(uni, ctxs):
        coin = u["name"]
        toks = u["tokens"]
        base_nm = tok_by_idx.get(toks[0], str(toks[0]))
        quote_nm = tok_by_idx.get(toks[1], str(toks[1]))
        vol_24h = float(ctx.get("dayNtlVlm") or 0.0)
        mid = float(ctx.get("midPx") or ctx.get("markPx") or 0.0)
        if vol_24h >= 50_000.0 and mid > 0.0 and quote_nm in ("USDC", "USDH", "USDT0"):
            markets.append({
                "coin": coin,
                "pair": f"{base_nm}/{quote_nm}",
                "base": base_nm,
                "quote": quote_nm,
                "vol_24h_usd": vol_24h,
                "mid": mid,
            })
    markets.sort(key=lambda x: -x["vol_24h_usd"])

    # Fetch live L2 BBO spread for top 35 spot markets in parallel
    ex = ThreadPoolExecutor(max_workers=10)
    def get_bbo(m: dict):
        try:
            d = post({"type": "l2Book", "coin": m["coin"]}, timeout=6.0)
            lvls = d.get("levels") or [[], []]
            if not lvls[0] or not lvls[1]:
                return m, None
            bid = float(lvls[0][0]["px"])
            ask = float(lvls[1][0]["px"])
            bid_sz_usd = bid * float(lvls[0][0]["sz"])
            ask_sz_usd = ask * float(lvls[1][0]["sz"])
            mid = 0.5 * (bid + ask)
            spr_bps = (ask - bid) / max(mid, 1e-18) * 1e4
            return m, {
                "bid": bid, "ask": ask, "mid": mid, "spread_bps": spr_bps,
                "top_bid_usd": bid_sz_usd, "top_ask_usd": ask_sz_usd,
            }
        except Exception:
            return m, None

    enriched = []
    for m, bbo in ex.map(get_bbo, markets[:35]):
        if bbo:
            m.update(bbo)
            m["net_spread_after_8bp_tier0_rt"] = round(bbo["spread_bps"] - 2.0 * TIER0_MAKER_FEE_BPS, 2)
            enriched.append(m)

    print("=" * 92)
    print("  AUDIT B: HYPERCORE PURE-SPOT CLOB TIER-0 MAKER TRUTH TEST (+4.0 bps/side = 8.0 bps RT!)")
    print(f"  Active Spot Markets (>=$50k/24h): {len(enriched)} scanned")
    print("=" * 92)
    print(f"  {'PAIR':14s} {'COIN':8s} {'24h VOL ($)':>13s} {'SPREAD':>8s} {'NET vs 8bp RT':>14s} {'TOP BID/ASK ($)':>18s}")
    for m in enriched[:20]:
        print(
            f"  {m['pair']:14s} {m['coin']:8s} ${m['vol_24h_usd']:>12,.0f} {m['spread_bps']:>7.2f}bp "
            f"{m['net_spread_after_8bp_tier0_rt']:>+12.2f}bp   ${m['top_bid_usd']:,.0f} / ${m['top_ask_usd']:,.0f}",
            flush=True,
        )

    # Pick targets for 90-second live markout + trade tape test:
    #   - Top 3 majors (HYPE, UETH, UBTC)
    #   - Up to 5 widest-spread liquid mid-caps (spread >= 7.5 bps & 24h vol >= $100k)
    majors = [m for m in enriched if m["base"] in ("HYPE", "UETH", "UBTC", "USOL") and m["quote"] == "USDC"][:4]
    wide_mids = [m for m in enriched if m not in majors and m["spread_bps"] >= 7.5 and m["vol_24h_usd"] >= 100_000.0]
    wide_mids.sort(key=lambda x: -(x["spread_bps"] - 8.0) * min(x["vol_24h_usd"], 5_000_000.0))
    targets = majors + wide_mids[:5]

    print(f"\n  Running 90-second live orderbook + real trade-tape markout audit on {len(targets)} pairs: {[t['pair'] for t in targets]}...", flush=True)

    # Poll every 3 seconds for 90 seconds (30 ticks): record mid price series + real trades (`recentTrades`)
    mid_hist: dict[str, list[tuple[float, float, float, float]]] = defaultdict(list)  # (ts_s, bid, ask, mid)
    seen_tids: dict[str, set[int]] = defaultdict(set)
    trades_by_coin: dict[str, list[dict]] = defaultdict(list)

    t0 = time.time()
    for step in range(30):
        now = time.time()
        def poll_one(t: dict):
            c = t["coin"]
            try:
                bk = post({"type": "l2Book", "coin": c}, timeout=5.0)
                tr = post({"type": "recentTrades", "coin": c}, timeout=5.0)
                return c, bk, tr
            except Exception:
                return c, None, None

        for c, bk, tr in ex.map(poll_one, targets):
            if bk and bk.get("levels") and bk["levels"][0] and bk["levels"][1]:
                b = float(bk["levels"][0][0]["px"])
                a = float(bk["levels"][1][0]["px"])
                mid_hist[c].append((now, b, a, 0.5 * (b + a)))
            if isinstance(tr, list):
                for x in tr:
                    tid = int(x.get("tid", 0))
                    t_ms = int(x.get("time", 0))
                    if tid not in seen_tids[c] and t_ms / 1000.0 >= t0 - 5.0:
                        seen_tids[c].add(tid)
                        trades_by_coin[c].append({
                            "ts": t_ms / 1000.0,
                            "side": x.get("side"),  # 'B' = taker bought (hit ask), 'A' = taker sold (hit bid)
                            "px": float(x["px"]),
                            "sz": float(x["sz"]),
                            "ntl": float(x["px"]) * float(x["sz"]),
                        })
        if step < 29:
            time.sleep(3.0)

    ex.shutdown(wait=False)

    # Evaluate REAL maker markout on every observed retail taker fill!
    # If taker hits our passive quote:
    #   - Taker buys ('B') -> we SOLD at `px`; 15s later mid is `mid_15s` -> gross markout (bps) = (px - mid_15s)/px * 1e4
    #   - Taker sells ('A') -> we BOUGHT at `px`; 15s later mid is `mid_15s` -> gross markout (bps) = (mid_15s - px)/px * 1e4
    # Subtract REAL +4.0 bps Tier-0 maker fee per side (one-way markout vs mid must exceed +4.0 bps!)
    results = []
    for t in targets:
        c = t["coin"]
        hist = mid_hist[c]
        trs = [x for x in trades_by_coin[c] if x["ts"] >= t0]
        spreads = [(a - b) / m * 1e4 for _, b, a, m in hist if m > 0]
        med_spr = float(np.median(spreads)) if spreads else 0.0

        mk_5s, mk_15s, mk_30s = [], [], []
        tot_ntl = sum(x["ntl"] for x in trs)
        for tr in trs:
            # Find mid at ts+5s, ts+15s, ts+30s
            for hor, bucket in ((5.0, mk_5s), (15.0, mk_15s), (30.0, mk_30s)):
                fut = [m for ts, _, _, m in hist if ts >= tr["ts"] + hor]
                if fut:
                    m_fut = fut[0]
                    if tr["side"] == "B":  # we sold at tr["px"]
                        bps = (tr["px"] - m_fut) / tr["px"] * 1e4
                    else:  # we bought at tr["px"]
                        bps = (m_fut - tr["px"]) / tr["px"] * 1e4
                    bucket.append(bps)

        mean_15s_gross = float(np.mean(mk_15s)) if mk_15s else 0.0
        mean_15s_net_tier0 = mean_15s_gross - TIER0_MAKER_FEE_BPS
        mean_15s_net_ref = mean_15s_gross - TIER0_REF_FEE_BPS
        # Assume optimistic 15% top-of-book queue share, capped at $1,500/fill, scaled to 24h
        est_our_vol_24h = min(t["vol_24h_usd"] * 0.15, 60_000.0)
        est_daily_net_tier0 = est_our_vol_24h * (mean_15s_net_tier0 / 1e4)
        est_daily_net_0bp = est_our_vol_24h * (mean_15s_gross / 1e4)

        row = {
            "pair": t["pair"],
            "coin": c,
            "vol_24h_usd": round(t["vol_24h_usd"], 0),
            "median_spread_bps": round(med_spr, 2),
            "trades_90s": len(trs),
            "tape_vol_90s_usd": round(tot_ntl, 1),
            "gross_maker_markout_5s_bps": round(float(np.mean(mk_5s)), 2) if mk_5s else None,
            "gross_maker_markout_15s_bps": round(mean_15s_gross, 2) if mk_15s else None,
            "gross_maker_markout_30s_bps": round(float(np.mean(mk_30s)), 2) if mk_30s else None,
            "net_15s_after_4bp_tier0_fee_bps": round(mean_15s_net_tier0, 2) if mk_15s else None,
            "net_15s_after_384bp_ref_fee_bps": round(mean_15s_net_ref, 2) if mk_15s else None,
            "est_daily_usd_at_tier0_4bp": round(est_daily_net_tier0, 2) if mk_15s else None,
            "est_daily_usd_at_tier4_0bp": round(est_daily_net_0bp, 2) if mk_15s else None,
        }
        results.append(row)
        print(
            f"  {t['pair']:14s} spr={med_spr:5.2f}bp | fills90s={len(trs):4d} (${tot_ntl:>8,.0f}) | "
            f"gross15s={mean_15s_gross:+6.2f}bp | NET(Tier0 4bp)={mean_15s_net_tier0:+6.2f}bp (${est_daily_net_tier0:+6.2f}/d) | "
            f"NET(Tier4 0bp)=${est_daily_net_0bp:+6.2f}/d",
            flush=True,
        )

    out = {
        "tier0_maker_fee_bps_per_side": TIER0_MAKER_FEE_BPS,
        "tier0_round_trip_fee_bps": 2.0 * TIER0_MAKER_FEE_BPS,
        "markets_clearing_8bp_rt_count": sum(1 for m in enriched if m["net_spread_after_8bp_tier0_rt"] > 0),
        "top_25_spot_census": enriched[:25],
        "live_90s_markout_audit": results,
    }
    Path("results/hypercore_spot_tier0_truth.json").write_text(json.dumps(out, indent=2))
    print("\n=== SAVED -> results/hypercore_spot_tier0_truth.json ===", flush=True)


if __name__ == "__main__":
    main()
