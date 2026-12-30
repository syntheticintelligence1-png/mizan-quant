#!/usr/bin/env python3
"""
ROBINHOOD CHAIN (ChainId 4663) — DEEP NATIVE UNISWAP v4 POOL DISSECTOR (Read-Only)
Decodes exact currency0/currency1 symbols, fee tiers, hook addresses, routers, active depth,
and real USD 24h volume + daily fee revenue for the top active Uniswap v4 pools on
PoolManager 0x8366a39cc670b4001a1121b8f6a443a643e40951!
"""
import json, urllib.request

RPC = "https://rpc.mainnet.chain.robinhood.com"
BS_API = "https://robinhoodchain.blockscout.com/api"
POOL_MGR = "0x8366a39cc670b4001a1121b8f6a443a643e40951"
TOPIC_INIT = "0xdd466e674ea557f56295e2d0218a125ea4b4f0f6f3307b95f85e6110838d6438"
TOPIC_SWAP = "0x40e9cecb9f5f1f1c5b9c97dec2917b7ee92e57ba5563708daca94dd84ad7112f"

def rpc(m, p):
    req = urllib.request.Request(
        RPC,
        data=json.dumps({"jsonrpc":"2.0","id":1,"method":m,"params":p}).encode(),
        headers={"Content-Type":"application/json","User-Agent":"mizan-rh-v4/1.0"},
    )
    with urllib.request.urlopen(req, timeout=15) as r:
        j = json.loads(r.read())
        if "result" in j and j["result"] is not None:
            return j["result"]
        raise RuntimeError(j.get("error"))

def get_sym_dec(addr):
    if addr == "0x0000000000000000000000000000000000000000":
        return ("ETH", 18)
    sym = "?"
    dec = 18
    try:
        res = rpc("eth_call", [{"to": addr, "data": "0x95d89b41"}, "latest"])
        raw = bytes.fromhex(res[2:])
        if len(raw) == 32:
            sym = raw.rstrip(b"\x00").decode("utf-8", errors="ignore") or "?"
        elif len(raw) >= 64:
            sl = int.from_bytes(raw[32:64], "big")
            sym = raw[64:64+sl].decode("utf-8", errors="ignore") or "?"
    except Exception:
        pass
    try:
        res = rpc("eth_call", [{"to": addr, "data": "0x313ce567"}, "latest"])
        if res and len(res) >= 66:
            dec = int(res[2:66], 16)
    except Exception:
        pass
    return (sym, dec)

def dec_i256(h):
    v = int(h, 16)
    return v - (1 << 256) if v >= (1 << 255) else v

def bs_find_init(pid):
    # Query Blockscout Etherscan-compatible logs API for Initialize(pid)!
    url = (f"{BS_API}?module=logs&action=getLogs&fromBlock=0&toBlock=latest"
           f"&address={POOL_MGR}&topic0={TOPIC_INIT}&topic0_1_opr=and&topic1={pid}")
    req = urllib.request.Request(url, headers={"User-Agent":"mizan-rh-v4/1.0"})
    try:
        with urllib.request.urlopen(req, timeout=15) as r:
            res = json.loads(r.read()).get("result", [])
            if isinstance(res, list) and res:
                return res[0]
    except Exception as e:
        return None
    return None

head = int(rpc("eth_blockNumber", []), 16)
b_head = rpc("eth_getBlockByNumber", [hex(head), False])
b_old  = rpc("eth_getBlockByNumber", [hex(head - 3000), False])
dt_sec = max(1, int(b_head["timestamp"], 16) - int(b_old["timestamp"], 16))
scale_24h = 86400.0 / dt_sec

# Grab last 3,000 blocks of v4 Swap logs on PoolManager
swaps = []
for b0 in range(head - 2999, head + 1, 1000):
    b1 = min(head, b0 + 999)
    swaps.extend(rpc("eth_getLogs", [{"address": POOL_MGR, "topics": [TOPIC_SWAP], "fromBlock": hex(b0), "toBlock": hex(b1)}]))

by_pid = {}
for lg in swaps:
    by_pid.setdefault(lg["topics"][1], []).append(lg)

print(f"=== ROBINHOOD CHAIN v4 POOL DISSECTOR (HEAD #{head:,}, {len(swaps)} swaps in {dt_sec}s, {len(by_pid)} active pools) ===")
ETH_USD = 1453.0
USD_STABLES = {"USDG", "USDC", "USDT", "USDS", "DAI", "USD0"}
sym_cache = {}

for pid, evs in sorted(by_pid.items(), key=lambda x: -len(x[1]))[:12]:
    ini = bs_find_init(pid)
    if ini:
        c0 = ("0x" + ini["topics"][2][-40:]).lower()
        c1 = ("0x" + ini["topics"][3][-40:]).lower()
        d = ini["data"][2:]
        fee_flag = int(d[0:64], 16)
        ts_raw = int(d[64:128], 16)
        ts = ts_raw - (1 << 256) if ts_raw >= (1 << 255) else ts_raw
        hk = ("0x" + d[128+24:192]).lower()
        if c0 not in sym_cache: sym_cache[c0] = get_sym_dec(c0)
        if c1 not in sym_cache: sym_cache[c1] = get_sym_dec(c1)
        s0, d0 = sym_cache[c0]
        s1, d1 = sym_cache[c1]
    else:
        c0 = c1 = hk = "?"
        s0 = s1 = "?"
        d0 = d1 = 18
        fee_flag = 0; ts = 0

    # Compute real 24h USD volume, fee distribution, unique routers, and live liquidity!
    fees = set()
    routers = {}
    vol_usd = 0.0
    last_L = 0
    last_sp = 0.0
    for lg in evs:
        snd = "0x" + lg["topics"][2][-40:]
        routers[snd] = routers.get(snd, 0) + 1
        dd = lg["data"][2:]
        a0 = abs(dec_i256(dd[0:64])) / (10**d0)
        a1 = abs(dec_i256(dd[64:128])) / (10**d1)
        last_sp = int(dd[128:192], 16) / (2**96)
        last_L = int(dd[192:256], 16)
        f = int(dd[320:384], 16)
        fees.add(f)
        if s0 in USD_STABLES: vol_usd += a0
        elif s1 in USD_STABLES: vol_usd += a1
        elif s0 in ("ETH", "WETH"): vol_usd += a0 * ETH_USD
        elif s1 in ("ETH", "WETH"): vol_usd += a1 * ETH_USD

    vol_24h = vol_usd * scale_24h
    sw_24h = int(len(evs) * scale_24h)
    avg_fee_bp = (sum(fees) / len(fees)) / 100.0 if fees else 0.0
    fee_rev_d = vol_24h * (avg_fee_bp / 10000.0)
    # Approximate active depth L*sqrt(P) in USD
    depth_usd = 0.0
    if last_sp > 0 and last_L > 0:
        if s0 in USD_STABLES: depth_usd = (last_L / last_sp) / (10**d0)
        elif s1 in USD_STABLES: depth_usd = (last_L * last_sp) / (10**d1)
        elif s0 in ("ETH", "WETH"): depth_usd = ((last_L / last_sp) / (10**d0)) * ETH_USD
        elif s1 in ("ETH", "WETH"): depth_usd = ((last_L * last_sp) / (10**d1)) * ETH_USD

    hk_tag = "NO-HOOK" if hk == "0x0000000000000000000000000000000000000000" else f"HOOK={hk[:10]}..{hk[-4:]}"
    dyn_tag = "DYN" if fee_flag == 0x800000 else f"FIX({fee_flag/100:.1f}bp)"
    top_r = sorted(routers.items(), key=lambda x: -x[1])[:2]
    print(f"  {pid[:12]} | {s0:7s}/{s1:7s} | {dyn_tag:12s} ts={ts:4d} | {hk_tag:19s} | sw/d={sw_24h:7,d} | vol/d=${vol_24h:10,.0f} | feePool/d=${fee_rev_d:8,.0f} | L√P=${depth_usd:10,.0f} | routers={[(r[:8],c) for r,c in top_r]}")
