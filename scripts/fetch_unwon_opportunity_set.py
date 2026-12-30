#!/usr/bin/env python3
"""
Fetch a selection-bias-free REAL UNWON Ethereum Mainnet opportunity set from inside the live MIZAN v3.1
canary window (blocks #26616500 .. #26617100, when MIZAN v3.1 was live & active on Mainnet):
  - Captures real external WETH/USDC swaps on Uniswap v3 1bp (0xE055...) & CanonV4 5bp (0x7233...)
    that MIZAN v3.1 NEVER WON (bypassed MIZAN completely), filtering to retail/mid-size orders ($50 - $5,000).
  - For each unwon swap at block B, queries exact pre-trade (B - 1) states of MIZAN + all 3 competing venues
    via a single Multicall3.aggregate3 call, plus real block+5 60s reference price and actual tx effectiveGasPrice.
  - Also enriches canary_42_pretrade_competing_quotes.json with exact `transactionIndex` for every fill
    (explicitly resolving same-block fills #30 and #31 in block #26623294).
"""
import json, math, os, time, urllib.request

RPCS = [
    os.environ.get("ETH_RPC_URL", "").strip(),
    "https://eth.drpc.org",
    "https://mainnet.gateway.tenderly.co",
]
RPCS = [r for r in RPCS if r]

MULTICALL3 = "0xcA11bde05977b3631167028862bE2a173976CA11"
STATE_VIEW = "0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227"
PM = "0x000000000004444c5dc75cB358380D2e3dE08A90"
MIZAN_PID = "926062d8c7bf7ecaf7bc63af31e3d4c5f524e578f9fb76c2c6946b56ac113dcd"
CANON_V4_PID = "72331fcb696b0151904c03584b66dc8365bc63f8a144d89a773384e3a579ca73"
V3_1BP = "0xE0554a476A092703abdB3Ef35c80e0D76d32939F"
V3_5BP = "0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640"
V3_SWAP_TOPIC = "0xc42079f94a6350d7e6235f29174924f928cc2ac818eb64fed8004e115fbcca67"
V4_SWAP_TOPIC = "0x40e9cecb9f5f1f1c5b9c97dec2917b7ee92e57ba5563708daca94dd84ad7112f"
Q96 = 1 << 96


def encode_aggregate3(calls):
    n = len(calls)
    head = [f"{0x20:064x}", f"{n:064x}"]
    tuples = []
    for target, cd in calls:
        raw = bytes.fromhex(cd[2:] if cd.startswith("0x") else cd)
        pad = raw + b"\x00" * (((len(raw) + 31) // 32) * 32 - len(raw))
        tuples.append(f"{int(target,16):064x}{0:064x}{0x60:064x}{len(raw):064x}{pad.hex()}")
    off = n * 32
    offs = []
    for t in tuples:
        offs.append(f"{off:064x}")
        off += len(t) // 2
    return "0x82ad56cb" + "".join(head) + "".join(offs) + "".join(tuples)


def decode_aggregate3(hex_res):
    b = bytes.fromhex(hex_res[2:])
    arr_off = int.from_bytes(b[0:32], "big")
    n = int.from_bytes(b[arr_off:arr_off + 32], "big")
    base = arr_off + 32
    outs = []
    for i in range(n):
        rel = int.from_bytes(b[base + i * 32:base + (i + 1) * 32], "big")
        t = base + rel
        ok = int.from_bytes(b[t:t + 32], "big") == 1
        doff = int.from_bytes(b[t + 32:t + 64], "big")
        dlen = int.from_bytes(b[t + doff:t + doff + 32], "big")
        assert ok
        outs.append("0x" + b[t + doff + 32:t + doff + 32 + dlen].hex())
    return outs


MC_DATA = encode_aggregate3([
    (STATE_VIEW, "0xc815641c" + MIZAN_PID),
    (STATE_VIEW, "0xfa6793d5" + MIZAN_PID),
    (V3_1BP, "0x3850c7bd"),
    (V3_1BP, "0x1a686502"),
    (V3_5BP, "0x3850c7bd"),
    (V3_5BP, "0x1a686502"),
    (STATE_VIEW, "0xc815641c" + CANON_V4_PID),
    (STATE_VIEW, "0xfa6793d5" + CANON_V4_PID),
])


def rpc_one(method, params, start_idx=0):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    for attempt in range(4):
        for k in range(len(RPCS)):
            url = RPCS[(start_idx + k) % len(RPCS)]
            try:
                req = urllib.request.Request(url, data=body, headers={"Content-Type": "application/json", "User-Agent": "curl/8.5.0"})
                with urllib.request.urlopen(req, timeout=10) as r:
                    d = json.loads(r.read().decode())
                res = d.get("result")
                if res is not None:
                    return res
            except Exception:
                continue
        time.sleep(0.4 * (attempt + 1))
    raise RuntimeError(f"RPC {method} failed")


def s256(h):
    v = int(h, 16)
    return v - (1 << 256) if v >= (1 << 255) else v


def parse_slot0(hexstr):
    d = hexstr[2:]
    return int(d[0:64], 16), s256(d[64:128])


def main():
    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    comp_path = os.path.join(repo_root, "results", "canary_42_pretrade_competing_quotes.json")
    comp = json.load(open(comp_path))

    # 1. Enrich exact transactionIndex on all 42 fills (especially resolving same-block #30 & #31!)
    won_txs = set()
    changed = False
    for idx, rec in enumerate(comp["fills"], 1):
        won_txs.add(rec["tx"].lower())
        if "tx_index" not in rec:
            rcpt = rpc_one("eth_getTransactionReceipt", [rec["tx"]], start_idx=idx)
            rec["tx_index"] = int(rcpt.get("transactionIndex", "0x0"), 16)
            changed = True
    if changed:
        with open(comp_path, "w") as fp:
            json.dump(comp, fp, indent=2)
        print(f"Enriched tx_index on 42 fills (#30 tx_idx={comp['fills'][29]['tx_index']}, #31 tx_idx={comp['fills'][30]['tx_index']})", flush=True)

    # 2. Pull REAL UNWON swaps on CanonV4 5bp + Uni v3 1bp inside live canary window #26616500 .. #26616750 (250 blocks = ~50 min)
    from_blk, to_blk = 26616500, 26616750
    v4_logs = rpc_one("eth_getLogs", [{
        "address": PM,
        "fromBlock": hex(from_blk),
        "toBlock": hex(to_blk),
        "topics": [V4_SWAP_TOPIC, "0x" + CANON_V4_PID],
    }], start_idx=0)
    v3_logs = rpc_one("eth_getLogs", [{
        "address": V3_1BP,
        "fromBlock": hex(from_blk),
        "toBlock": hex(to_blk),
        "topics": [V3_SWAP_TOPIC],
    }], start_idx=1)
    print(f"Window #{from_blk}..#{to_blk}: found {len(v4_logs)} CanonV4 swaps and {len(v3_logs)} Uni v3 1bp swaps", flush=True)

    # Parse candidate unwon swaps in realistic retail/mid-size $50 - $5,000 bucket (excluding any tx that already hit MIZAN)
    cands = []
    seen_tx = set()
    for lg in v4_logs:
        txh = lg["transactionHash"].lower()
        if txh in won_txs or txh in seen_tx:
            continue
        blk = int(lg["blockNumber"], 16)
        txi = int(lg["transactionIndex"], 16)
        d = lg["data"][2:]
        a0 = s256(d[0:64]) / 1e18  # v4 Swap: positive = pool received? Wait: pool_dETH = -a0, pool_dUSDC = -a1
        a1 = s256(d[64:128]) / 1e6
        vol = abs(a1)
        if 50.0 <= vol <= 5000.0:
            seen_tx.add(txh)
            # If pool_dETH = -a0 < 0, pool SOLD ETH -> router BOUGHT ETH (side = SELL_ETH from pool perspective)
            side = "SELL_ETH" if (-a0) < 0 else "BUY_ETH"
            cands.append({"venue": "canon_v4_5bp", "blk": blk, "tx_index": txi, "tx": txh, "side": side, "vol_usd": round(vol, 4)})

    for lg in v3_logs:
        txh = lg["transactionHash"].lower()
        if txh in won_txs or txh in seen_tx:
            continue
        blk = int(lg["blockNumber"], 16)
        txi = int(lg["transactionIndex"], 16)
        d = lg["data"][2:]
        # v3 Swap(sender, recipient, int256 amount0 (USDC), int256 amount1 (WETH), ...)
        # In v3: amount0 > 0 means pool RECEIVED USDC (router BOUGHT WETH -> pool SOLD ETH!)
        a0_usdc = s256(d[0:64]) / 1e6
        a1_eth = s256(d[64:128]) / 1e18
        vol = abs(a0_usdc)
        if 50.0 <= vol <= 5000.0:
            seen_tx.add(txh)
            side = "SELL_ETH" if a0_usdc > 0 else "BUY_ETH"
            cands.append({"venue": "v3_1bp", "blk": blk, "tx_index": txi, "tx": txh, "side": side, "vol_usd": round(vol, 4)})

    cands.sort(key=lambda x: (x["blk"], x["tx_index"]))
    # Take up to 40 evenly spread unwon orders (mix of CanonV4 5bp and Uni v3 1bp)
    if len(cands) > 40:
        step = len(cands) / 40.0
        selected = [cands[int(i * step)] for i in range(40)]
    else:
        selected = cands

    print(f"Selected {len(selected)} unwon real Mainnet orders ($50-$5,000) to snapshot...", flush=True)

    unwon_records = []
    p60_cache = {}
    for idx, c in enumerate(selected, 1):
        blk = c["blk"]
        pre_tag = hex(blk - 1)
        mc_hex = rpc_one("eth_call", [{"to": MULTICALL3, "data": MC_DATA}, pre_tag], start_idx=idx)
        res = decode_aggregate3(mc_hex)
        rcpt = rpc_one("eth_getTransactionReceipt", [c["tx"]], start_idx=idx + 1)

        if (blk + 5) not in p60_cache:
            s60_hex = rpc_one("eth_call", [{"to": V3_1BP, "data": "0x3850c7bd"}, hex(blk + 5)], start_idx=idx)
            sp60, _ = parse_slot0(s60_hex)
            p60_cache[blk + 5] = 1e12 / ((sp60 / Q96) ** 2)
        p60 = p60_cache[blk + 5]

        m_sp, m_tick = parse_slot0(res[0])
        m_liq = int(res[1], 16)
        v31_sp, v31_tick = parse_slot0(res[2])
        v31_liq = int(res[3], 16)
        v35_sp, v35_tick = parse_slot0(res[4])
        v35_liq = int(res[5], 16)
        cv4_sp, cv4_tick = parse_slot0(res[6])
        cv4_liq = int(res[7], 16)

        eff_gas_wei = int(rcpt.get("effectiveGasPrice", "0x0"), 16)
        m_px = (m_sp / Q96) ** 2 * 1e12
        v31_px = 1e12 / ((v31_sp / Q96) ** 2)
        v35_px = 1e12 / ((v35_sp / Q96) ** 2)
        cv4_px = (cv4_sp / Q96) ** 2 * 1e12

        rec = {
            "order_index": idx,
            "source_venue_won": c["venue"],
            "blk": blk,
            "pre_blk": blk - 1,
            "tx_index": c["tx_index"],
            "tx": c["tx"],
            "side": c["side"],
            "parent_vol_usd": c["vol_usd"],
            "eff_gas_price_gwei": round(eff_gas_wei / 1e9, 4),
            "mizan_pre": {"sqrtPriceX96": str(m_sp), "tick": m_tick, "liquidity": str(m_liq), "px_usd": round(m_px, 4)},
            "v3_1bp_pre": {"sqrtPriceX96": str(v31_sp), "tick": v31_tick, "liquidity": str(v31_liq), "px_usd": round(v31_px, 4)},
            "v3_5bp_pre": {"sqrtPriceX96": str(v35_sp), "tick": v35_tick, "liquidity": str(v35_liq), "px_usd": round(v35_px, 4)},
            "canon_v4_5bp_pre": {"sqrtPriceX96": str(cv4_sp), "tick": cv4_tick, "liquidity": str(cv4_liq), "px_usd": round(cv4_px, 4)},
            "p60_v3_1bp": round(p60, 4),
        }
        unwon_records.append(rec)
        print(f"UNWON #{idx:2d} blk={blk} ({c['venue']:12s}) {c['side']:8s} vol=${c['vol_usd']:7.2f} gas={eff_gas_wei/1e9:4.2f}g | mizan=${m_px:.2f} v3_1bp=${v31_px:.2f} p60=${p60:.2f}", flush=True)

    out_path = os.path.join(repo_root, "results", "unwon_mainnet_opportunity_set.json")
    with open(out_path, "w") as fp:
        json.dump({
            "network": "Ethereum Mainnet",
            "window_blocks": [from_blk, to_blk],
            "note": "Real external WETH/USDC swaps ($50-$5,000) executed on Uni v3 1bp or CanonV4 5bp during the live MIZAN v3.1 canary window that MIZAN NEVER WON.",
            "orders": unwon_records,
        }, fp, indent=2)
    print(f"\nSAVED {len(unwon_records)} REAL UNWON MAINNET ORDERS -> {out_path}", flush=True)


if __name__ == "__main__":
    main()
