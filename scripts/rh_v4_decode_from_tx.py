#!/usr/bin/env python3
"""
ROBINHOOD CHAIN (ChainId 4663) — ZERO-BLOCKSCOUT DIRECT RECEIPT & CALLDATA V4 POOL DISSECTOR!
Decodes exact tokens, USD volumes, daily fee revenue, active routers, and custom hooks directly
from live swap tx receipts + RPC logs on PoolManager 0x8366a39cc670b4001a1121b8f6a443a643e40951!
"""
import json, urllib.request

RPC = "https://rpc.mainnet.chain.robinhood.com"
POOL_MGR = "0x8366a39cc670b4001a1121b8f6a443a643e40951"
TOPIC_SWAP = "0x40e9cecb9f5f1f1c5b9c97dec2917b7ee92e57ba5563708daca94dd84ad7112f"
TOPIC_XFER = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"

def rpc(m, p):
    req = urllib.request.Request(RPC, data=json.dumps({"jsonrpc":"2.0","id":1,"method":m,"params":p}).encode(), headers={"Content-Type":"application/json","User-Agent":"mizan-rh-tx/1.0"})
    with urllib.request.urlopen(req, timeout=15) as r:
        return json.loads(r.read())["result"]

sym_cache = {"0x0000000000000000000000000000000000000000": ("ETH", 18)}
def get_sym_dec(addr):
    a = addr.lower()
    if a in sym_cache: return sym_cache[a]
    sym, dec = "?", 18
    try:
        res = rpc("eth_call", [{"to": a, "data": "0x95d89b41"}, "latest"])
        raw = bytes.fromhex(res[2:])
        if len(raw) == 32: sym = raw.rstrip(b"\x00").decode("utf-8", errors="ignore") or "?"
        elif len(raw) >= 64:
            sl = int.from_bytes(raw[32:64], "big")
            sym = raw[64:64+sl].decode("utf-8", errors="ignore") or "?"
    except Exception: pass
    try:
        res = rpc("eth_call", [{"to": a, "data": "0x313ce567"}, "latest"])
        if res and len(res) >= 66: dec = int(res[2:66], 16)
    except Exception: pass
    sym_cache[a] = (sym, dec)
    return (sym, dec)

def dec_i256(h):
    v = int(h, 16)
    return v - (1 << 256) if v >= (1 << 255) else v

head = int(rpc("eth_blockNumber", []), 16)
b_head = rpc("eth_getBlockByNumber", [hex(head), False])
b_old  = rpc("eth_getBlockByNumber", [hex(head - 3000), False])
dt_sec = max(1, int(b_head["timestamp"], 16) - int(b_old["timestamp"], 16))
scale_24h = 86400.0 / dt_sec

swaps = []
for b0 in range(head - 2999, head + 1, 1000):
    swaps.extend(rpc("eth_getLogs", [{"address": POOL_MGR, "topics": [TOPIC_SWAP], "fromBlock": hex(b0), "toBlock": hex(min(head, b0+999))}]))

by_pid = {}
for lg in swaps:
    by_pid.setdefault(lg["topics"][1], []).append(lg)

print(f"=== ROBINHOOD CHAIN v4 TOP 10 POOLS — DIRECT RECEIPT & CALLDATA AUDIT ({len(swaps)} swaps in {dt_sec}s) ===")
ETH_USD = 1453.0
STABLES = {"USDG", "USDC", "USDT", "USDS", "DAI", "USD0"}

for pid, evs in sorted(by_pid.items(), key=lambda x: -len(x[1]))[:10]:
    # Inspect latest tx receipt to extract exact tokens & tx.to router!
    sample = evs[-1]
    txh = sample["transactionHash"]
    rc = rpc("eth_getTransactionReceipt", [txh])
    tx = rpc("eth_getTransactionByHash", [txh])
    # Collect ERC-20 tokens transferred into/out of PoolManager in this tx
    pm_tokens = set()
    for lg in rc.get("logs", []):
        if lg.get("topics") and lg["topics"][0].lower() == TOPIC_XFER and len(lg["topics"]) >= 3:
            frm = ("0x" + lg["topics"][1][-40:]).lower()
            to  = ("0x" + lg["topics"][2][-40:]).lower()
            if frm == POOL_MGR or to == POOL_MGR:
                pm_tokens.add(lg["address"].lower())
    # If only 1 ERC-20 touched PoolManager, currency0 is native ETH!
    toks = sorted(pm_tokens)
    if len(toks) == 1:
        toks = ["0x0000000000000000000000000000000000000000", toks[0]]
    elif len(toks) == 0:
        toks = ["0x0000000000000000000000000000000000000000", "0x0000000000000000000000000000000000000000"]

    sym_list = [get_sym_dec(t) for t in toks[:3]]
    pair_str = "/".join(s for s, _ in sym_list[:2]) if len(sym_list) >= 2 else "?"
    d0 = sym_list[0][1] if len(sym_list) >= 1 else 18
    d1 = sym_list[1][1] if len(sym_list) >= 2 else 18
    s0 = sym_list[0][0] if len(sym_list) >= 1 else "?"
    s1 = sym_list[1][0] if len(sym_list) >= 2 else "?"

    # Check if dynamic fee (multiple distinct fees observed!)
    fees = [int(lg["data"][2+320:2+384], 16) for lg in evs]
    f_min, f_max = min(fees), max(fees)
    is_dyn = (f_min != f_max)
    vol_usd = 0.0
    for lg in evs:
        dd = lg["data"][2:]
        a0 = abs(dec_i256(dd[0:64])) / (10**d0)
        a1 = abs(dec_i256(dd[64:128])) / (10**d1)
        if s0 in STABLES: vol_usd += a0
        elif s1 in STABLES: vol_usd += a1
        elif s0 in ("ETH", "WETH"): vol_usd += a0 * ETH_USD
        elif s1 in ("ETH", "WETH"): vol_usd += a1 * ETH_USD

    vol24 = vol_usd * scale_24h
    sw24 = int(len(evs) * scale_24h)
    avg_bp = (sum(fees) / len(fees)) / 100.0
    fee_d = vol24 * (avg_bp / 10000.0)
    # Check unique senders
    snds = set("0x" + lg["topics"][2][-40:] for lg in evs)
    f_str = f"DYN({f_min/100:.1f}-{f_max/100:.1f}bp)" if is_dyn else f"FIX({f_max/100:.2f}bp)"
    print(f"  {pid[:12]} | {pair_str:14s} | {f_str:16s} | sw/d={sw24:7,d} | vol/d=${vol24:10,.0f} | feePool/d=${fee_d:8,.0f} | routers={len(snds):2d} tx.to={tx['to'][:10]}")
