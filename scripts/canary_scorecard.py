#!/usr/bin/env python3
"""
MIZAN v3 — Live Ethereum Mainnet 7-14 Day Canary Scorecard & Grant Telemetry Auditor.

Queries live Ethereum Mainnet RPC for your deployed MizanDynamicFeeHook pool and reports:
  1. Organic Fill Count, USD Volume & Exact Router Breakdown
     (UniversalRouter, CoW Protocol, MetaMask, 1inch, Odos, ParaSwap, KyberSwap, Direct Solvers)
  2. Realized 60-Second Post-Fill Markout (+5 blocks vs canonical Uniswap v3 ETH/USDC 1bp anchor)
  3. Exact Real On-Chain L1 Gas Spent on `updateOracle()` and `recenterBand()` (from real receipts!)
  4. `MODE_REBAL` Zero-Taker-Fee Band Exits & 2-Sided Recoveries

Zero external dependencies (Python stdlib only).

Usage:
  # Audit your deployed canary pool over the last 7 days (168h):
  python scripts/canary_scorecard.py \
      --pool-id 0x<YOUR_POOL_ID> \
      --hook 0x<DEPLOYED_HOOK_28C0> \
      --manager 0x<DEPLOYED_BAND_MANAGER> \
      --hours 168 \
      --rpc "$ETH_READ_RPC"

  # Smoke-test decoder & 60s markout pipeline on a live mainnet v4 hook pool (last 200 blocks):
  python scripts/canary_scorecard.py --smoke-test
"""

import argparse
import json
import os
import sys
import time
import urllib.request
from collections import defaultdict

DEFAULT_RPCS = [
    "https://ethereum-rpc.publicnode.com",
    "https://eth.drpc.org",
    "https://1rpc.io/eth",
    "https://eth.llamarpc.com",
]
DEPLOY_BLOCK_MIZAN_V3 = 26603270
MIZAN_V3_LIVE_PID = "0xfc80435f494a467011b68448b445d7800a5de267fc0d608058440c6ded75134a"
POOL_MANAGER = "0x000000000004444c5dc75cB358380D2e3dE08A90"
STATE_VIEW = "0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227"
USDC_ADDR = "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48"
V3_WETH_USDC_1BP = "0xE0554a476A092703abdB3Ef35c80e0D76d32939F"

# Uniswap v4 PoolManager Swap(bytes32 indexed id, address indexed sender, int128 amount0, int128 amount1, uint160 sqrtPriceX96, uint128 liquidity, int24 tick, uint24 fee)
TOPIC_V4_SWAP = "0x40e9cecb9f5f1f1c5b9c97dec2917b7ee92e57ba5563708daca94dd84ad7112f"
# MizanDynamicFeeHook OracleUpdated(bytes32 indexed poolId, uint64 px1e8, uint16 volEwma, uint24 modeFlags)
# MizanBandManager BandRecentered(int24 oldLower, int24 oldUpper, uint128 oldLiq, int24 newLower, int24 newUpper, uint128 newLiq, uint24 rebalanceModeFlags)
KNOWN_ROUTERS = {
    "0x66a9893cc07d91d95644aedd05d03f95e1dba8af": "Uniswap UniversalRouter v4",
    "0x3fc91a3afd70395cd496c647d5a6cc9d4b2b7fad": "Uniswap UniversalRouter v3",
    "0x9008d19f58aabd9ed0d60971565aa8510560ab41": "CoW Protocol Settlement",
    "0x881d40237659c251811cec9c364ef91dc08d300c": "MetaMask SwapRouter",
    "0x111111125421ca6dc452d289314280a0f8842a65": "1inch AggregationRouter v6",
    "0xcf5540fffcdc3d510b18bfca6d2b9987b0772559": "Odos Router v2",
    "0xdef171fe48cf0115b1d80b88dc8eab59176fee57": "ParaSwap Augustus v5",
    "0x6a000f20005980200259b80c5102003040001068": "ParaSwap Augustus v6",
    "0x6131b5fae19ea4f9d964eac0408e4408b66337b5": "KyberSwap MetaAggregationRouter",
    "0x0000000000001ff3684f28c67538d4d072c22734": "0x AllowanceHolder",
}


def rpc_call(rpc_urls, method, params):
    payload = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    last_err = None
    for attempt in range(2):
        for url in rpc_urls:
            try:
                req = urllib.request.Request(
                    url,
                    data=payload,
                    headers={"Content-Type": "application/json", "User-Agent": "mizan-canary-scorecard/3.0"},
                )
                with urllib.request.urlopen(req, timeout=15) as resp:
                    data = json.loads(resp.read().decode())
                if "result" in data and data["result"] is not None:
                    return data["result"]
                last_err = data.get("error")
            except Exception as exc:
                last_err = str(exc)
        time.sleep(0.35 * (attempt + 1))
    raise RuntimeError(f"RPC {method} failed across {rpc_urls}: {last_err}")


def signed_int(word_hex, bits=256):
    v = int(word_hex, 16)
    if v >= (1 << (bits - 1)):
        v -= (1 << bits)
    return v


def fetch_v3_eth_price_at_block(rpc_urls, block_num, cache):
    if block_num in cache:
        return cache[block_num]
    # slot0() selector = 0x3850c7bd on v3 WETH/USDC 1bp (currency0=USDC 6dec, currency1=WETH 18dec)
    raw = rpc_call(rpc_urls, "eth_call", [{"to": V3_WETH_USDC_1BP, "data": "0x3850c7bd"}, hex(block_num)])
    sqrt_p = int(raw[2:66], 16)
    if sqrt_p == 0:
        return 0.0
    # price_1_per_0 = (sqrtP / 2^96)^2 = WETH_wei / USDC_1e6 -> USD per ETH = 1e12 / price_1_per_0
    p_raw = (sqrt_p / (2**96)) ** 2
    eth_usd = 1e12 / p_raw if p_raw > 0 else 0.0
    cache[block_num] = eth_usd
    return eth_usd


def get_logs_chunked(rpc_urls, address, topics, from_block, to_block, step=1000):
    out = []
    cur = from_block
    while cur <= to_block:
        end = min(cur + step - 1, to_block)
        logs = rpc_call(
            rpc_urls,
            "eth_getLogs",
            [{"address": address, "topics": topics, "fromBlock": hex(cur), "toBlock": hex(end)}],
        )
        out.extend(logs)
        cur = end + 1
    return out


def classify_router(tx_to, sender_topic):
    to_l = (tx_to or "").lower()
    if to_l in KNOWN_ROUTERS:
        return KNOWN_ROUTERS[to_l]
    if sender_topic:
        s_addr = "0x" + sender_topic[-40:].lower()
        if s_addr in KNOWN_ROUTERS:
            return KNOWN_ROUTERS[s_addr]
    return f"DirectSolver/Contract({to_l[:10]}..)"


def run_scorecard(args):
    rpc_urls = [u.strip() for u in args.rpc.split(",") if u.strip()]
    for u in DEFAULT_RPCS:
        if u not in rpc_urls:
            rpc_urls.append(u)

    head_hex = rpc_call(rpc_urls, "eth_blockNumber", [])
    head_blk = int(head_hex, 16)

    if args.smoke_test:
        # Smoke-test against live Ethereum Mainnet DynamicFee hook pool 0xe74394bc... over last 150 blocks!
        pool_id = "0x72331fcb696b0151904c03584b66dc8365bc63f8a144d89a773384e3a579ca73"
        lookback_blocks = 120
        hook_addr = None
        mgr_addr = None
        label = "SMOKE-TEST (Live Canonical v4 ETH/USDC, 120 blocks)"
    else:
        if not args.pool_id:
            sys.exit("ERROR: provide --pool-id 0x... (or pass --smoke-test)")
        pool_id = args.pool_id.lower()
        lookback_blocks = max(10, int(args.hours * 300))  # 12s blocks -> 300 blocks/hour
        hook_addr = args.hook.lower() if args.hook else None
        mgr_addr = args.manager.lower() if args.manager else None
        label = f"MIZAN v3 LIVE CANARY ({args.hours:.1f}h / {lookback_blocks} blocks)"

    # Leave 6 blocks headroom so +5 block (60s) post-fill markout is available for every fill!
    to_blk = max(1, head_blk - 6)
    from_blk = max(1, to_blk - lookback_blocks)
    if args.from_block > 0:
        from_blk = max(from_blk, args.from_block)
    elif pool_id == MIZAN_V3_LIVE_PID:
        from_blk = max(from_blk, DEPLOY_BLOCK_MIZAN_V3)
    print("========================================================================================")
    print(f"  {label}")
    print(f"  PoolId : {pool_id}")
    print(f"  Window : blocks #{from_blk} .. #{to_blk} (head #{head_blk})")
    print("========================================================================================")

    swap_logs = get_logs_chunked(rpc_urls, POOL_MANAGER, [TOPIC_V4_SWAP, pool_id], from_blk, to_blk, step=1000)
    # Cap tx lookups on ultra-busy smoke-test canonical pool so smoke test finishes in <10s
    if args.smoke_test and len(swap_logs) > 25:
        swap_logs = swap_logs[-25:]

    px_cache = {}
    router_fills = defaultdict(int)
    router_vol_usd = defaultdict(float)
    total_vol_usd = 0.0
    total_markout_usd = 0.0
    total_fee_pips_weighted = 0.0
    fill_records = []

    for lg in swap_logs:
        blk = int(lg["blockNumber"], 16)
        txh = lg["transactionHash"]
        data = lg["data"][2:]
        if len(data) < 6 * 64:
            continue
        amt0 = signed_int(data[0:64], 256)      # ETH wei delta (from swapper's perspective: <0 means pool received ETH)
        amt1 = signed_int(data[64:128], 256)    # USDC 1e6 delta
        fee_pips = int(data[320:384], 16) & 0xFFFFFF

        tx = rpc_call(rpc_urls, "eth_getTransactionByHash", [txh])
        router = classify_router(tx.get("to") if tx else None, lg["topics"][2] if len(lg["topics"]) > 2 else None)

        eth_px_t0 = fetch_v3_eth_price_at_block(rpc_urls, blk, px_cache)
        eth_px_t60 = fetch_v3_eth_price_at_block(rpc_urls, blk + 5, px_cache)
        if eth_px_t0 <= 0 or eth_px_t60 <= 0:
            continue

        # Pool's inventory delta = -(swapper's delta)!
        # Note Uniswap v4 Swap event emits caller's amount0/amount1 (negative = paid into pool, positive = taken from pool).
        pool_d_eth = (-amt0) / 1e18
        pool_d_usdc = (-amt1) / 1e6
        notional_usd = abs(pool_d_usdc) if abs(pool_d_usdc) > 0 else abs(pool_d_eth) * eth_px_t0
        # Realized 60s LP markout in USD: value of pool's inventory change marked at t+60s (+5 blocks)!
        markout_60s_usd = pool_d_eth * eth_px_t60 + pool_d_usdc
        markout_60s_bps = (markout_60s_usd / notional_usd * 10_000.0) if notional_usd > 0 else 0.0

        router_fills[router] += 1
        router_vol_usd[router] += notional_usd
        total_vol_usd += notional_usd
        total_markout_usd += markout_60s_usd
        total_fee_pips_weighted += fee_pips * notional_usd

        fill_records.append({
            "block": blk,
            "tx": txh,
            "router": router,
            "notional_usd": round(notional_usd, 2),
            "fee_bps": round(fee_pips / 100.0, 2),
            "eth_px_t0": round(eth_px_t0, 2),
            "eth_px_t60": round(eth_px_t60, 2),
            "markout_60s_usd": round(markout_60s_usd, 4),
            "markout_60s_bps": round(markout_60s_bps, 2),
        })

    # Audit real on-chain L1 keeper gas (OracleUpdated + BandRecentered receipts)
    oracle_gas_usd = 0.0
    recenter_gas_usd = 0.0
    oracle_updates = 0
    recenter_events = 0
    rebal_mode_entries = 0
    rebal_mode_recoveries = 0
    seen_gas_txs = set()

    if hook_addr:
        hook_logs = get_logs_chunked(rpc_urls, hook_addr, None, from_blk, to_blk, step=1000)
        for lg in hook_logs:
            txh = lg["transactionHash"]
            if txh in seen_gas_txs:
                continue
            seen_gas_txs.add(txh)
            rcpt = rpc_call(rpc_urls, "eth_getTransactionReceipt", [txh])
            if not rcpt:
                continue
            gas_used = int(rcpt["gasUsed"], 16)
            eff_px = int(rcpt.get("effectiveGasPrice", "0x0"), 16)
            blk = int(rcpt["blockNumber"], 16)
            eth_px = fetch_v3_eth_price_at_block(rpc_urls, blk, px_cache)
            oracle_gas_usd += (gas_used * eff_px / 1e18) * eth_px
            oracle_updates += 1

    if mgr_addr:
        mgr_logs = get_logs_chunked(rpc_urls, mgr_addr, None, from_blk, to_blk, step=1000)
        for lg in mgr_logs:
            txh = lg["transactionHash"]
            data = lg["data"][2:]
            if len(data) >= 7 * 64:
                mode_flags = int(data[6 * 64 : 7 * 64], 16)
                recenter_events += 1
                if mode_flags != 0:
                    rebal_mode_entries += 1
                else:
                    rebal_mode_recoveries += 1
            if txh in seen_gas_txs:
                continue
            seen_gas_txs.add(txh)
            rcpt = rpc_call(rpc_urls, "eth_getTransactionReceipt", [txh])
            if not rcpt:
                continue
            gas_used = int(rcpt["gasUsed"], 16)
            eff_px = int(rcpt.get("effectiveGasPrice", "0x0"), 16)
            blk = int(rcpt["blockNumber"], 16)
            eth_px = fetch_v3_eth_price_at_block(rpc_urls, blk, px_cache)
            recenter_gas_usd += (gas_used * eff_px / 1e18) * eth_px

    total_gas_usd = oracle_gas_usd + recenter_gas_usd
    net_pnl_usd = total_markout_usd - total_gas_usd
    avg_markout_bps = (total_markout_usd / total_vol_usd * 10_000.0) if total_vol_usd > 0 else 0.0
    avg_fee_bps = (total_fee_pips_weighted / total_vol_usd / 100.0) if total_vol_usd > 0 else 0.0

    print(f"  Fills Observed     : {len(fill_records)}")
    print(f"  Total Volume       : ${total_vol_usd:,.2f}")
    print(f"  Avg Dynamic Fee    : {avg_fee_bps:.2f} bps")
    print(f"  60s Markout (Gross): ${total_markout_usd:+,.4f} ({avg_markout_bps:+.2f} bps)")
    print(f"  L1 Keeper Gas      : -${total_gas_usd:,.4f} (oracle={oracle_updates} txs ${oracle_gas_usd:.4f} | recenter={recenter_events} txs ${recenter_gas_usd:.4f})")
    print(f"  NET REALIZED P&L   : ${net_pnl_usd:+,.4f}")
    print(f"  MODE_REBAL Audit   : entries={rebal_mode_entries} | 2-sided recoveries={rebal_mode_recoveries}")
    print("  --- Router Breakdown ---")
    for r, cnt in sorted(router_fills.items(), key=lambda kv: -router_vol_usd[kv[0]]):
        print(f"    {r:34s} : {cnt:4d} fills | ${router_vol_usd[r]:12,.2f}")

    summary = {
        "label": label,
        "pool_id": pool_id,
        "from_block": from_blk,
        "to_block": to_blk,
        "fills": len(fill_records),
        "volume_usd": round(total_vol_usd, 2),
        "avg_fee_bps": round(avg_fee_bps, 2),
        "gross_60s_markout_usd": round(total_markout_usd, 4),
        "gross_60s_markout_bps": round(avg_markout_bps, 2),
        "oracle_updates": oracle_updates,
        "oracle_gas_usd": round(oracle_gas_usd, 4),
        "recenter_events": recenter_events,
        "recenter_gas_usd": round(recenter_gas_usd, 4),
        "rebal_mode_entries": rebal_mode_entries,
        "rebal_mode_recoveries": rebal_mode_recoveries,
        "net_realized_pnl_usd": round(net_pnl_usd, 4),
        "router_breakdown": {
            r: {"fills": router_fills[r], "volume_usd": round(router_vol_usd[r], 2)}
            for r in sorted(router_fills.keys(), key=lambda k: -router_vol_usd[k])
        },
        "recent_fills": fill_records[-20:],
    }
    if args.out:
        os.makedirs(os.path.dirname(args.out) or ".", exist_ok=True)
        with open(args.out, "w", encoding="utf-8") as fh:
            json.dump(summary, fh, indent=2)
        print(f"  Saved report -> {args.out}")


if __name__ == "__main__":
    p = argparse.ArgumentParser(description="MIZAN v3 Live Ethereum Mainnet Canary Scorecard")
    p.add_argument("--pool-id", default=os.environ.get("POOL_ID", ""), help="Uniswap v4 PoolId (bytes32)")
    p.add_argument("--hook", default=os.environ.get("HOOK_ADDRESS", ""), help="Deployed MizanDynamicFeeHook address")
    p.add_argument("--manager", default=os.environ.get("BAND_MANAGER_ADDRESS", ""), help="Deployed MizanBandManager address")
    p.add_argument("--hours", type=float, default=24.0, help="Lookback window in hours (e.g. 24, 168, 336)")
    p.add_argument("--from-block", type=int, default=0, help="Optional floor start block (avoids pre-deploy scan)")
    p.add_argument("--rpc", default=os.environ.get("ETH_READ_RPC", "https://ethereum-rpc.publicnode.com"), help="Comma-separated Ethereum RPC URLs")
    p.add_argument("--out", default="", help="Optional output JSON path")
    p.add_argument("--smoke-test", action="store_true", help="Smoke-test live mainnet decoder & 60s markout on canonical v4 ETH/USDC")
    run_scorecard(p.parse_args())
