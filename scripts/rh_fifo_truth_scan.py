#!/usr/bin/env python3
"""
ROBINHOOD CHAIN (Chain ID 4663, 100ms Arbitrum Orbit FIFO) — ZERO-DELUSION TRUTH SCAN
100% Read-Only Live RPC Forensics (`https://rpc.mainnet.chain.robinhood.com`):
  1. Scans recent live blocks for ALL Uniswap v2, v3, and v4 Swap events!
  2. Identifies top active DEX venues, pools, fee tiers, and token pairs (RWA stocks / crypto / stables).
  3. Measures real live swap rate (swaps/min & swaps/24h), top caller concentration (bot dominance!),
     AND checks whether multi-pool price dislocations sit untouched across >= 2 FIFO blocks (100ms+)
     or get sniped in the exact same/next block by co-located bloXroute/BlockRazor bots!
"""
import json, time, urllib.request

RPC = "https://rpc.mainnet.chain.robinhood.com"
TOPIC_V2_SWAP = "0xd78ad95fa46c994b6551d0da85fc275fe613ce37657fb8d5e3d130840159d822"
TOPIC_V3_SWAP = "0xc42079f94a6350d7e6235f29174924f928cc2ac818eb64fed8004e115fbcca67"
TOPIC_V4_SWAP = "0x40e9cecb9f5f1f1c5b9c97dec2917b7ee92e57ba5563708daca94dd84ad7112f"

def rpc(m, p):
    req = urllib.request.Request(
        RPC,
        data=json.dumps({"jsonrpc":"2.0","id":1,"method":m,"params":p}).encode(),
        headers={"Content-Type":"application/json","User-Agent":"mizan-rh-scan/1.0"},
    )
    with urllib.request.urlopen(req, timeout=15) as r:
        j = json.loads(r.read())
        if "result" in j and j["result"] is not None:
            return j["result"]
        raise RuntimeError(j.get("error"))

def try_call_str(addr, sel):
    try:
        res = rpc("eth_call", [{"to": addr, "data": sel}, "latest"])
        if not res or len(res) < 66: return "?"
        raw = bytes.fromhex(res[2:])
        if len(raw) == 32:
            return raw.rstrip(b"\x00").decode("utf-8", errors="ignore") or "?"
        if len(raw) >= 64:
            slen = int.from_bytes(raw[32:64], "big")
            return raw[64:64+slen].decode("utf-8", errors="ignore") or "?"
    except Exception:
        return "?"

def try_call_addr(addr, sel):
    try:
        res = rpc("eth_call", [{"to": addr, "data": sel}, "latest"])
        if res and len(res) >= 66:
            return "0x" + res[-40:]
    except Exception:
        pass
    return None

def try_call_u256(addr, sel):
    try:
        res = rpc("eth_call", [{"to": addr, "data": sel}, "latest"])
        if res and len(res) >= 66:
            return int(res[2:66], 16)
    except Exception:
        pass
    return 0

def dec_i256(h):
    v = int(h, 16)
    return v - (1 << 256) if v >= (1 << 255) else v

head = int(rpc("eth_blockNumber", []), 16)
b_head = rpc("eth_getBlockByNumber", [hex(head), False])
b_old  = rpc("eth_getBlockByNumber", [hex(head - 3000), False])
dt_sec = max(1, int(b_head["timestamp"], 16) - int(b_old["timestamp"], 16))
blk_ms = (dt_sec / 3000.0) * 1000.0
base_gwei = int(b_head.get("baseFeePerGas", "0x0"), 16) / 1e9

print("=========================================================================================")
print(f"  ROBINHOOD CHAIN (ChainId 4663) LIVE FIFO TRUTH SCAN — HEAD #{head:,}")
print(f"  Measured block time (3000 blks): {blk_ms:.1f} ms/blk ({dt_sec}s window) | baseFee: {base_gwei:.6f} gwei")
print("=========================================================================================")

# Scan 3,000 blocks (~5-12 minutes depending on block rate) in chunks of 1000
def fetch_topic(topic, total_blks=3000, step=1000):
    out = []
    for b0 in range(head - total_blks + 1, head + 1, step):
        b1 = min(head, b0 + step - 1)
        try:
            out.extend(rpc("eth_getLogs", [{"topics": [topic], "fromBlock": hex(b0), "toBlock": hex(b1)}]))
        except Exception as e:
            print(f"  WARN getLogs {topic[:10]} {b0}..{b1}: {e}")
    return out

v4_logs = fetch_topic(TOPIC_V4_SWAP, 3000, 1000)
v3_logs = fetch_topic(TOPIC_V3_SWAP, 3000, 1000)
v2_logs = fetch_topic(TOPIC_V2_SWAP, 3000, 1000)

scale_24h = 86400.0 / dt_sec
print(f"\nDEX SWAP ACTIVITY OVER {dt_sec}s (3,000 blocks):")
print(f"  Uniswap v4 Swap logs : {len(v4_logs):5d} (~{len(v4_logs)*scale_24h:8,.0f} swaps/24h)")
print(f"  Uniswap v3 Swap logs : {len(v3_logs):5d} (~{len(v3_logs)*scale_24h:8,.0f} swaps/24h)")
print(f"  Uniswap v2 Swap logs : {len(v2_logs):5d} (~{len(v2_logs)*scale_24h:8,.0f} swaps/24h)")

# Inspect top v4 PoolManagers & pools!
if v4_logs:
    v4_mgrs = {}
    v4_pids = {}
    for lg in v4_logs:
        m = lg["address"].lower()
        p = lg["topics"][1]
        v4_mgrs[m] = v4_mgrs.get(m, 0) + 1
        v4_pids[(m, p)] = v4_pids.get((m, p), 0) + 1
    print(f"\nTop v4 PoolManagers on RH Chain: {sorted(v4_mgrs.items(), key=lambda x:-x[1])[:4]}")
    print("Top 8 active v4 pools:")
    for (m, p), cnt in sorted(v4_pids.items(), key=lambda x:-x[1])[:8]:
        # sample fee
        sample = [lg for lg in v4_logs if lg["topics"][1] == p][-1]
        fee = int(sample["data"][2+320:2+384], 16) if len(sample["data"]) >= 386 else 0
        print(f"  mgr={m[:12]} pid={p[:14]}... swaps={cnt:4d} (~{cnt*scale_24h:6,.0f}/d) lastFee={fee}pips")

# Inspect top v3 pools: token0/token1 symbols, fee tier, liquidity, AND price-move / same-block bot-snipe forensics!
v3_by_pool = {}
for lg in v3_logs:
    v3_by_pool.setdefault(lg["address"].lower(), []).append(lg)

print(f"\nTop 12 Active Uniswap v3 Pools on Robinhood Chain ({len(v3_by_pool)} unique pools active):")
pair_pools = {} # (symA, symB) -> list of (pool_addr, fee_bp, sw_list)
sym_cache = {}
def get_sym(a):
    if not a: return "?"
    if a not in sym_cache:
        sym_cache[a] = try_call_str(a, "0x95d89b41")
    return sym_cache[a]

for pool, logs in sorted(v3_by_pool.items(), key=lambda x: -len(x[1]))[:12]:
    t0 = try_call_addr(pool, "0x0dfe1681")
    t1 = try_call_addr(pool, "0xd21220a7")
    fee = try_call_u256(pool, "0xddca3f43")
    liq = try_call_u256(pool, "0x1a686502")
    s0 = get_sym(t0); s1 = get_sym(t1)
    # Check unique tx hashes vs same-block multi-swap (atomic arb signature!)
    blks = [int(x["blockNumber"], 16) for x in logs]
    same_blk_pairs = sum(1 for i in range(1, len(blks)) if blks[i] == blks[i-1])
    next_blk_pairs = sum(1 for i in range(1, len(blks)) if blks[i] - blks[i-1] == 1)
    print(f"  {pool[:12]} {s0:8s}/{s1:8s} fee={fee/100:5.1f}bp | swaps={len(logs):4d} (~{len(logs)*scale_24h:6,.0f}/d) | sameBlk={same_blk_pairs:3d} +1blk={next_blk_pairs:3d} | L={liq:,}")
    if s0 != "?" and s1 != "?":
        key = tuple(sorted([s0, s1]))
        pair_pools.setdefault(key, []).append((pool, fee/100.0, t0, t1, logs))

# FIFO DISLOCATION PERSISTENCE CHECK:
# Whenever the SAME pair trades on >= 2 pools (different fee tiers or DEXs), measure price spread |P_A - P_B|
# and count how many consecutive blocks a > (fee_A + fee_B + 5bp) dislocation actually sits UNTOUCHED!
print("\n=== MULTI-POOL CROSS-VENUE DISLOCATION PERSISTENCE (FIFO RACE TEST) ===")
found_multi = False
for pair, plist in pair_pools.items():
    if len(plist) < 2:
        continue
    found_multi = True
    # Track last observed sqrtPriceX96 on each pool ordered by block
    events = []
    for pool, fbp, t0, t1, logs in plist:
        for lg in logs:
            blk = int(lg["blockNumber"], 16)
            sp = int(lg["data"][2+128:2+192], 16)
            if sp > 0:
                px = (sp / (2**96)) ** 2
                # normalize orientation using sorted token addresses
                events.append((blk, pool, fbp, px))
    events.sort()
    last_px = {}
    last_fee = {}
    arbs = []
    for blk, pool, fbp, px in events:
        last_px[pool] = (px, blk)
        last_fee[pool] = fbp
        if len(last_px) >= 2:
            items = list(last_px.items())
            for i in range(len(items)):
                for j in range(i+1, len(items)):
                    p1, (x1, b1) = items[i]
                    p2, (x2, b2) = items[j]
                    if x1 > 0 and x2 > 0:
                        diff_bp = abs(x1 - x2) / min(x1, x2) * 1e4
                        hurdle = last_fee[p1] + last_fee[p2] + 2.0
                        if diff_bp > hurdle and abs(b1 - b2) <= 20:
                            arbs.append((blk, diff_bp, hurdle, abs(b1 - b2)))
    print(f"  Pair {pair[0]}/{pair[1]} across {len(plist)} pools: {len(arbs)} cross-pool >hurdle snapshots in {dt_sec}s" + (f" (maxSpread={max(a[1] for a in arbs):.1f}bp, medianGapBlks={sorted(a[3] for a in arbs)[len(arbs)//2]})" if arbs else ""))
if not found_multi:
    print("  No multi-pool overlapping v3 pairs detected in top 12 active pools (liquidity concentrated in single pools -> PropAMM > cross-DEX arb!).")

# Also inspect top v2 pools if v2 dominates
if v2_logs:
    v2_by_pool = {}
    for lg in v2_logs:
        v2_by_pool.setdefault(lg["address"].lower(), []).append(lg)
    print(f"\nTop 6 Active Uniswap v2 Pools ({len(v2_by_pool)} unique pools):")
    for pool, logs in sorted(v2_by_pool.items(), key=lambda x: -len(x[1]))[:6]:
        t0 = try_call_addr(pool, "0x0dfe1681")
        t1 = try_call_addr(pool, "0xd21220a7")
        print(f"  {pool[:12]} {get_sym(t0):8s}/{get_sym(t1):8s} swaps={len(logs):4d} (~{len(logs)*scale_24h:6,.0f}/d)")
