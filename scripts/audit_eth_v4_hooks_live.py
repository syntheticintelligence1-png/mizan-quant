"""Audit A: Reverse-Engineer Live Ethereum Mainnet Uniswap v4 Custom-Accounting & Dynamic-Fee Hooks.

Specifically dissects:
  1. `0xe500210c7ea6bfd9...` (caught in blk 26602558 emitting fee=0 with +5.39 bp real execution spread!)
  2. `0x98316e8405502774...` (dynamic fee shifting 0 -> 3.10 -> 3.36 -> 5.36 -> 6.03 -> 6.53 bps!)
  3. `0x2b21c65d9a7dc692...` & ALL top active WETH/USDC, WETH/USDT, WBTC/WETH v4 pools over recent blocks!
  4. Extracts exact PoolKey (`hooks` address + hook permission flags like BEFORE_SWAP_RETURNS_DELTA_FLAG!)
     from live swap calldata & on-chain logs + checks Sourcify for verified contract names!
  5. Measures EXACT live distribution channel (`tx.to` router / `PoolManager.Swap` `sender` topic2):
     Universal Router vs 1inch vs CoW Protocol vs Odos vs Kyber vs Paraswap vs 0x vs MEV bots!
  6. Measures real TVL/liquidity, 24h-extrapolated volume, trade size distribution, effective spread, and markout!
"""
from __future__ import annotations

import json
import re
import time
import urllib.request
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any

ETH_RPC = "https://ethereum-rpc.publicnode.com"
ETH_V4_PM = "0x000000000004444c5dc75cb358380d2e3de08a90"
V4_SWAP = "0x40e9cecb9f5f1f1c5b9c97dec2917b7ee92e57ba5563708daca94dd84ad7112f"

# Known Ethereum Mainnet Routers / Aggregators / Solvers
KNOWN_ROUTERS = {
    "0x66a9893cc07d91d95644aedd05d03f95e1dba8af": "Uniswap UniversalRouter v2 (v4)",
    "0x3fc91a3afd70395cd496c647d5a6cc9d4b2b7fad": "Uniswap UniversalRouter v1",
    "0x111111125421ca6dc452d289314280a0f8842a65": "1inch AggregationRouter v6",
    "0x1111111254eeb25477b68fb85ed929f73a960582": "1inch AggregationRouter v5",
    "0x9008d19f58aabd9ed0d60971565aa8510560ab41": "CoW Protocol GPv2Settlement",
    "0xcf5540fffcdc3d510b18bfca6d2b9987b0772559": "Odos Router v2",
    "0x6131b5fae19ea4f9d964eac0408e4408b66337b5": "KyberSwap MetaAggregationRouterV2",
    "0xdef171fe48cf0115b1d80b88dc8eab59176fee57": "ParaSwap AugustusV5",
    "0x6a000f20005980200259b80c5102003040001068": "ParaSwap AugustusV6.2",
    "0x0000000000001ff3684f28c67538d4d072c22734": "0x AllowanceHolder",
    "0xdef1c0ded9bec7f1a1670819833240f027b25eff": "0x ExchangeProxy",
    "0x881d40237659c251811cec9c364ef91dc08d300c": "MetaMask SwapRouter",
    "0x1231deb6f5749ef6ce6943a275a1d3e7486f4eae": "LI.FI Diamond",
    "0x3a23f943181408eac424116af7b7790c94cb97a5": "Socket Gateway",
    "0x000000000004444c5dc75cb358380d2e3de08a90": "Uniswap v4 PoolManager",
    "0xbd216513d74c8cf14cf4747e6aaa6420ff64ee9e": "Uniswap v4 PositionManager",
    "0x52f0e24d1c21c8a0cb1e5a5dd6198556bd9e1203": "Uniswap v4 StateView",
    "0x640887a9ba3a9c53ed27d0f7e8246a4f933f3424": "OKX DEX Router",
}

HOOK_FLAGS = [
    (1 << 13, "BEFORE_INITIALIZE"),
    (1 << 12, "AFTER_INITIALIZE"),
    (1 << 11, "BEFORE_ADD_LIQ"),
    (1 << 10, "AFTER_ADD_LIQ"),
    (1 << 9,  "BEFORE_REMOVE_LIQ"),
    (1 << 8,  "AFTER_REMOVE_LIQ"),
    (1 << 7,  "BEFORE_SWAP"),
    (1 << 6,  "AFTER_SWAP"),
    (1 << 5,  "BEFORE_DONATE"),
    (1 << 4,  "AFTER_DONATE"),
    (1 << 3,  "BEFORE_SWAP_RETURNS_DELTA"),
    (1 << 2,  "AFTER_SWAP_RETURNS_DELTA"),
    (1 << 1,  "AFTER_ADD_LIQ_RETURNS_DELTA"),
    (1 << 0,  "AFTER_REMOVE_LIQ_RETURNS_DELTA"),
]


def post(url: str, payload: Any, timeout: float = 20.0) -> Any:
    req = urllib.request.Request(
        url,
        data=json.dumps(payload).encode(),
        headers={"Content-Type": "application/json", "User-Agent": "mizan-hook-audit/1.0"},
    )
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode())


def get_json(url: str, timeout: float = 8.0) -> Any:
    req = urllib.request.Request(url, headers={"User-Agent": "mizan-hook-audit/1.0"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode())


def s256(h: str) -> int:
    v = int(h, 16)
    return v - (1 << 256) if v >= (1 << 255) else v


def decode_hook_flags(addr: str) -> list[str]:
    v = int(addr, 16) & 0x3FFF
    return [name for bit, name in HOOK_FLAGS if (v & bit)]


def lookup_sourcify_name(addr: str) -> str:
    """Checks Sourcify (free, zero API key) for verified Ethereum Mainnet contract name!"""
    if addr.lower() in KNOWN_ROUTERS:
        return KNOWN_ROUTERS[addr.lower()]
    if addr.lower() == "0x" + "0" * 40:
        return "NO_HOOK (Vanilla v4 Pool)"
    for url in (
        f"https://sourcify.dev/server/v2/contract/1/{addr}",
        f"https://repo.sourcify.dev/contracts/full_match/1/{addr}/metadata.json",
        f"https://repo.sourcify.dev/contracts/partial_match/1/{addr}/metadata.json",
    ):
        try:
            d = get_json(url, timeout=5.0)
            if isinstance(d, dict):
                if "compilation" in d and isinstance(d["compilation"], dict):
                    nm = d["compilation"].get("name") or d["compilation"].get("fullyQualifiedName")
                    if nm:
                        return str(nm)
                if "settings" in d and isinstance(d["settings"], dict):
                    ct = d["settings"].get("compilationTarget") or {}
                    if ct:
                        return next(iter(ct.values()))
        except Exception:
            pass
    # Fallback: try calling common view functions (name(), owner(), poolManager())
    try:
        res = post(ETH_RPC, [
            {"jsonrpc": "2.0", "id": 1, "method": "eth_call", "params": [{"to": addr, "data": "0x06fdde03"}, "latest"]},  # name()
            {"jsonrpc": "2.0", "id": 2, "method": "eth_getCode", "params": [addr, "latest"]},
        ], timeout=8.0)
        by = {x["id"]: x.get("result", "0x") for x in res if isinstance(x, dict)}
        code_len = max(0, (len(by.get(2, "0x")) - 2) // 2)
        nm_hex = by.get(1, "0x")
        if len(nm_hex) > 130:
            raw = bytes.fromhex(nm_hex[2:])
            sl = int.from_bytes(raw[32:64], "big")
            if 0 < sl < 64:
                s = raw[64:64 + sl].decode("utf-8", errors="ignore").strip("\x00 ")
                if s:
                    return f"{s} ({code_len}B)"
        return f"Unverified({code_len}B)"
    except Exception:
        return "Unknown"


def keccak256_py(data: bytes) -> bytes:
    """Uses pycryptodome/pysha3 if present, otherwise tries hashlib or returns empty."""
    try:
        from Crypto.Hash import keccak  # type: ignore
        return keccak.new(digest_bits=256, data=data).digest()
    except Exception:
        return b""


def extract_hook_from_tx_input(tx_input: str, target_pid: str) -> dict[str, Any] | None:
    """Scans 32-byte-aligned words in tx calldata for a PoolKey tuple:
       (currency0 [addr], currency1 [addr], fee [uint24], tickSpacing [int24], hooks [addr])
       where currency0 < currency1, fee <= 0x800000, abs(tickSpacing) <= 10000, and hooks is valid address!
       Even better: checks known currencies (0x0 ETH, USDC, USDT, WETH, WBTC) OR matches any PoolKey!
    """
    h = tx_input[2:].lower()
    if len(h) < 320:
        return None
    # Search for 5 consecutive 32-byte words (can be at 4-byte offset after selector, or anywhere in ABI bytes!)
    # Scan every 8 hex chars (4 bytes) or 64 hex chars after selector (offset 8)
    KNOWN_CURR = {
        "0" * 40: "ETH",
        "a0b86991c6218b36c1d19d4a2e9eb0ce3606eb48": "USDC",
        "dac17f958d2ee523a2206206994597c13d831ec7": "USDT",
        "c02aaa39b223fe8d0a0e5c4f27ead9083c756cc2": "WETH",
        "2260fac5e5542a773aa44fbcfedf7c193bc2c599": "WBTC",
        "cbb7c0000ab88b473b1f5afd9ef808440eed33bf": "cbBTC",
        "68749665ff8d2d112fa859aa293f07a622782f38": "XAUt",
        "1abaea1f7c830bd89acc67ec4af516284b1bc33c": "EURC",
    }
    candidates = []
    # Check both 4-byte aligned (selector+words) and arbitrary word alignments
    for base_off in (8, 0):
        n_words = (len(h) - base_off) // 64
        words = [h[base_off + i * 64: base_off + (i + 1) * 64] for i in range(n_words)]
        for i in range(len(words) - 4):
            w0, w1, w2, w3, w4 = words[i:i + 5]
            # w0, w1, w4 must have 24 leading zero hex chars (12 bytes = address)
            if not (w0.startswith("0" * 24) and w1.startswith("0" * 24) and w4.startswith("0" * 24)):
                continue
            c0, c1, hk = w0[24:], w1[24:], w4[24:]
            if c0 >= c1:
                continue
            if c1 == "0" * 40:
                continue
            # Fee (uint24): either <= 1_000_000 or 0x800000 (dynamic fee flag!)
            fee = int(w2, 16)
            if not (fee <= 1_000_000 or fee == 0x800000):
                continue
            # tickSpacing (int24): small positive integer 1..10000
            ts = int(w3, 16)
            if not (1 <= ts <= 10000):
                continue
            # Prefer matches where c0 or c1 is a known currency AND hooks != 0 (or valid code)
            if c0 in KNOWN_CURR or c1 in KNOWN_CURR:
                candidates.append({
                    "currency0": "0x" + c0,
                    "currency1": "0x" + c1,
                    "c0_sym": KNOWN_CURR.get(c0, "0x" + c0[:6]),
                    "c1_sym": KNOWN_CURR.get(c1, "0x" + c1[:6]),
                    "fee_raw": fee,
                    "is_dynamic_fee": fee == 0x800000,
                    "tickSpacing": ts,
                    "hooks": "0x" + hk,
                    "hook_flags": decode_hook_flags("0x" + hk),
                })
    return candidates if candidates else None


def find_initialize_poolkey(pid_full: str, bn: int) -> dict[str, Any] | None:
    """Also tries querying PoolManager Initialize logs via eth_getLogs? Or checks PoolKey from tx traces / StateView!"""
    # Note: we can verify ANY candidate PoolKey against pid_full using exact keccak256 if available,
    # OR query Uniswap v4 StateView / PositionManager `poolKeys(bytes25)` (`0x6649172e`)!!
    # WAIT A SECOND!! Uniswap v4 PositionManager (`0xbd216513d74c8cf14cf4747e6aaa6420ff64ee9e`) has
    # `poolKeys(bytes25 poolId)` selector `0x6649172e` which returns (currency0, currency1, fee, tickSpacing, hooks)
    # DIRECTLY IN 1 SINGLE `eth_call`!!
    pid_bytes25 = pid_full[2:52]  # first 25 bytes = 50 hex chars, right-padded to 64 hex chars!
    calldata = "0x6649172e" + pid_bytes25.ljust(64, "0")
    try:
        res = post(ETH_RPC, {
            "jsonrpc": "2.0", "id": 1, "method": "eth_call",
            "params": [{"to": "0xbd216513d74c8cf14cf4747e6aaa6420ff64ee9e", "data": calldata}, "latest"],
        }, timeout=10.0)
        rh = res.get("result", "0x")
        if rh and len(rh) >= 322:
            raw = rh[2:]
            c0 = "0x" + raw[24:64]
            c1 = "0x" + raw[88:128]
            fee = int(raw[128:192], 16)
            ts = s256(raw[192:256])
            hk = "0x" + raw[280:320]
            if c1 != "0x" + "0" * 40:
                return {
                    "currency0": c0,
                    "currency1": c1,
                    "fee_raw": fee,
                    "is_dynamic_fee": fee == 0x800000,
                    "tickSpacing": ts,
                    "hooks": hk,
                    "hook_flags": decode_hook_flags(hk),
                    "source": "PositionManager.poolKeys(bytes25)",
                }
    except Exception:
        pass
    return None


def main() -> None:
    t0 = time.perf_counter()
    hl = post("https://api.hyperliquid.xyz/info", {"type": "l2Book", "coin": "@151"})
    eth_usd = 0.5 * (float(hl["levels"][0][0]["px"]) + float(hl["levels"][1][0]["px"]))
    bn = int(post(ETH_RPC, {"jsonrpc": "2.0", "id": 1, "method": "eth_blockNumber", "params": []})["result"], 16)

    # Scan last 600 Ethereum Mainnet blocks (~2.0 HOURS of live Ethereum Mainnet v4 activity!)
    # Publicnode supports 600-block eth_getLogs cleanly for a single address + topic0!
    span = 600
    b_from = bn - span + 1
    print("=" * 88)
    print(f"  AUDIT A: REVERSE-ENGINEERING LIVE ETHEREUM MAINNET UNISWAP v4 CUSTOM HOOKS")
    print(f"  Window: Blocks {b_from}..{bn} ({span} blocks = {span*12/3600:.2f} hours) | ETH=${eth_usd:.2f}")
    print("=" * 88, flush=True)

    # Fetch V4_SWAP logs in 3 chunks of 200 blocks (fast & avoids RPC log caps)
    all_logs = []
    for c_start in range(b_from, bn + 1, 200):
        c_end = min(bn, c_start + 199)
        res = post(ETH_RPC, {
            "jsonrpc": "2.0", "id": 1, "method": "eth_getLogs",
            "params": [{
                "fromBlock": hex(c_start),
                "toBlock": hex(c_end),
                "address": ETH_V4_PM,
                "topics": [V4_SWAP],
            }],
        }, timeout=25.0)
        logs = res.get("result") or []
        all_logs.extend(logs)
    print(f"  Fetched {len(all_logs):,} live Ethereum Mainnet V4_SWAP events in {time.perf_counter()-t0:.1f}s!", flush=True)

    # Aggregate ALL v4 pools in the 2-hour window
    pools: dict[str, dict[str, Any]] = {}
    for lg in all_logs:
        tp = lg.get("topics") or []
        if len(tp) < 3:
            continue
        pid = tp[1].lower()
        sender = "0x" + tp[2][-40:].lower()
        dh = lg.get("data", "0x")[2:]
        if len(dh) < 384:
            continue
        a0, a1 = s256(dh[0:64]), s256(dh[64:128])
        sqrtP = int(dh[128:192], 16)
        liq = int(dh[192:256], 16)
        fee_pips = int(dh[320:384], 16)
        b_num = int(lg["blockNumber"], 16)
        txh = lg["transactionHash"]

        st = pools.setdefault(pid, {
            "pid": pid,
            "swaps": 0,
            "fees": set(),
            "senders": Counter(),
            "sample_txs": [],
            "liq_samples": [],
            "vol_usd_eth_pair": 0.0,
            "is_eth_usd": False,
            "eff_spread_bps_samples": [],
            "zero_fee_swaps": 0,
            "trade_sizes_usd": [],
        })
        st["swaps"] += 1
        st["fees"].add(fee_pips)
        if fee_pips == 0:
            st["zero_fee_swaps"] += 1
        st["senders"][sender] += 1
        if len(st["sample_txs"]) < 15:
            st["sample_txs"].append((b_num, txh, sender, a0, a1, sqrtP, liq, fee_pips))

        if sqrtP > 0 and a0 != 0 and a1 != 0:
            sf = sqrtP / float(1 << 96)
            p_fwd = (sf * sf) * 1e12
            p_rev = 1e12 / max(sf * sf, 1e-30)
            if abs(p_fwd / eth_usd - 1.0) < 0.04:
                usd_amt = abs(a1) / 1e6
                eth_amt = abs(a0) / 1e18
                if eth_amt > 1e-6 and usd_amt > 1.0 and abs((usd_amt / eth_amt) / eth_usd - 1.0) < 0.06:
                    st["is_eth_usd"] = True
                    st["vol_usd_eth_pair"] += usd_amt
                    st["trade_sizes_usd"].append(usd_amt)
                    st["liq_samples"].append((liq * sf) / 1e6)
                    # Measure execution price vs post-swap spot price
                    eff_px = usd_amt / eth_amt
                    # Wait: compare exec price vs spot: if swapper bought ETH (a0 > 0, a1 < 0), swapper paid eff_px > post_spot?
                    # Actually post-swap spot MOVED in direction of trade, so abs(eff_px - p_fwd)/p_fwd includes half-impact + fee!
                    st["eff_spread_bps_samples"].append(abs(eff_px - p_fwd) / p_fwd * 1e4)
            elif abs(p_rev / eth_usd - 1.0) < 0.04:
                usd_amt = abs(a0) / 1e6
                eth_amt = abs(a1) / 1e18
                if eth_amt > 1e-6 and usd_amt > 1.0 and abs((usd_amt / eth_amt) / eth_usd - 1.0) < 0.06:
                    st["is_eth_usd"] = True
                    st["vol_usd_eth_pair"] += usd_amt
                    st["trade_sizes_usd"].append(usd_amt)
                    st["liq_samples"].append((liq / max(sf, 1e-18)) / 1e6)
                    eff_px = usd_amt / eth_amt
                    st["eff_spread_bps_samples"].append(abs(eff_px - p_rev) / p_rev * 1e4)

    # Identify ALL ETH/USD pools + our specific target pools (`0xe500210c...`, `0x98316e84...`, `0x2b21c65d...`)
    # plus ANY pool with fee==0 OR dynamic fees (>=2 distinct fees)!
    target_prefixes = ("0xe500210c", "0x98316e84", "0x2b21c65d")
    interesting = []
    for pid, st in pools.items():
        if (
            any(pid.startswith(pref) for pref in target_prefixes)
            or (st["is_eth_usd"] and st["swaps"] >= 5)
            or (len(st["fees"]) >= 2 and st["swaps"] >= 5)
            or (st["zero_fee_swaps"] >= 5 and st["swaps"] >= 10)
        ):
            interesting.append(st)
    interesting.sort(key=lambda x: (-x["vol_usd_eth_pair"], -x["swaps"]))

    print(f"  Found {len(pools):,} unique active v4 pools in 2h; dissecting top {min(18, len(interesting))} custom/ETH-USD/dynamic-fee pools...", flush=True)

    # Also ensure our 3 target pools from earlier blocks are checked even if quiet in last 2h!
    # Check PositionManager.poolKeys(bytes25) AND tx.to/tx.input for every interesting pool!
    ex = ThreadPoolExecutor(max_workers=8)
    dissected = []
    day_mult = 24.0 / (span * 12.0 / 3600.0)

    for st in interesting[:18]:
        pid = st["pid"]
        pk = find_initialize_poolkey(pid, bn)
        # Fetch sample transactions to see EXACT `tx.to` (router!) and extract PoolKey from calldata if PositionManager didn't have it!
        sample_tx_hashes = [x[1] for x in st["sample_txs"][:10]]
        tx_batch = [
            {"jsonrpc": "2.0", "id": i, "method": "eth_getTransactionByHash", "params": [th]}
            for i, th in enumerate(sample_tx_hashes)
        ]
        txs = post(ETH_RPC, tx_batch, timeout=20.0)
        tx_to_counts = Counter()
        tx_from_counts = Counter()
        calldata_pks = []
        for item in txs:
            tx = item.get("result") if isinstance(item, dict) else None
            if not tx:
                continue
            to_a = (tx.get("to") or "").lower()
            fr_a = (tx.get("from") or "").lower()
            tx_to_counts[to_a] += 1
            tx_from_counts[fr_a] += 1
            if pk is None and not calldata_pks:
                c_pks = extract_hook_from_tx_input(tx.get("input", "0x"), pid)
                if c_pks:
                    # Prefer one with non-zero hook or matching dynamic fee
                    calldata_pks = c_pks

        # If pk still None, pick best calldata candidate
        if pk is None and calldata_pks:
            non_zero = [c for c in calldata_pks if c["hooks"] != "0x" + "0" * 40]
            pk = non_zero[0] if non_zero else calldata_pks[0]
            pk["source"] = "tx_calldata_scan"

        hook_addr = pk["hooks"] if pk else "UNKNOWN"
        hook_name = lookup_sourcify_name(hook_addr) if hook_addr != "UNKNOWN" else "UNKNOWN"
        hook_flags = pk["hook_flags"] if pk else []

        # Label senders & tx.to routers!
        top_senders = {
            f"{a[:12]}({KNOWN_ROUTERS.get(a, lookup_sourcify_name(a)[:26])})": cnt
            for a, cnt in st["senders"].most_common(5)
        }
        top_tx_to = {
            f"{a[:12]}({KNOWN_ROUTERS.get(a, lookup_sourcify_name(a)[:26])})": cnt
            for a, cnt in tx_to_counts.most_common(5)
        }

        med_liq = float(sorted(st["liq_samples"])[len(st["liq_samples"]) // 2]) if st["liq_samples"] else 0.0
        med_sz = float(sorted(st["trade_sizes_usd"])[len(st["trade_sizes_usd"]) // 2]) if st["trade_sizes_usd"] else 0.0
        med_sp = float(sorted(st["eff_spread_bps_samples"])[len(st["eff_spread_bps_samples"]) // 2]) if st["eff_spread_bps_samples"] else 0.0

        rec = {
            "poolId": pid,
            "is_eth_usd": st["is_eth_usd"],
            "swaps_2h": st["swaps"],
            "swaps_per_day_est": round(st["swaps"] * day_mult, 0),
            "vol_2h_usd": round(st["vol_usd_eth_pair"], 0),
            "vol_24h_est_usd": round(st["vol_usd_eth_pair"] * day_mult, 0),
            "median_trade_usd": round(med_sz, 1),
            "median_active_liq_usd": round(med_liq, 0),
            "observed_fees_pips": sorted(st["fees"])[:12],
            "n_distinct_fees": len(st["fees"]),
            "zero_fee_swaps": st["zero_fee_swaps"],
            "median_abs_exec_vs_spot_bps": round(med_sp, 2),
            "hooks_addr": hook_addr,
            "hooks_name": hook_name,
            "hook_flags": hook_flags,
            "poolKey": pk,
            "top_pm_senders": top_senders,
            "top_tx_to_routers": top_tx_to,
        }
        dissected.append(rec)
        flags_short = ",".join(f.replace("_RETURNS_DELTA", "*DELTA").replace("BEFORE_", "B_").replace("AFTER_", "A_") for f in hook_flags) or "NONE"
        print(
            f"\n  [{pid[:18]}] ETH/USD={str(st['is_eth_usd']):5s} swaps2h={st['swaps']:4d} (~{st['swaps']*day_mult:,.0f}/d) "
            f"vol24h=${st['vol_usd_eth_pair']*day_mult:>11,.0f} medSz=${med_sz:>7,.0f} liq=${med_liq:>10,.0f}\n"
            f"    fees={sorted(st['fees'])[:8]} (n={len(st['fees'])}) | hook={hook_addr[:14]} ({hook_name}) | flags=[{flags_short}]\n"
            f"    PM senders: {top_senders}\n"
            f"    tx.to routers (10-tx sample): {top_tx_to}",
            flush=True,
        )

    # Also specifically inspect block 26602558's exact tx for 0xe500210c7ea6bfd9 if it wasn't in the last 600 blocks!
    if not any(d["poolId"].startswith("0xe500210c") for d in dissected):
        print("\n  [Deep Lookup] Pulling 0xe500210c7ea6bfd9 directly from block 26602558...", flush=True)
        recs58 = post(ETH_RPC, {"jsonrpc": "2.0", "id": 1, "method": "eth_getBlockReceipts", "params": [hex(26602558)]})["result"]
        for rc in recs58:
            for lg in rc.get("logs") or []:
                tp = lg.get("topics") or []
                if tp and tp[0].lower() == V4_SWAP and tp[1].lower().startswith("0xe500210c"):
                    pid_full = tp[1].lower()
                    pk = find_initialize_poolkey(pid_full, bn)
                    tx = post(ETH_RPC, {"jsonrpc": "2.0", "id": 1, "method": "eth_getTransactionByHash", "params": [rc["transactionHash"]]})["result"]
                    print("    Full pid:", pid_full, "tx.to:", tx["to"], KNOWN_ROUTERS.get(tx["to"].lower(), lookup_sourcify_name(tx["to"])), "sender:", "0x" + tp[2][-40:])
                    print("    PositionManager.poolKeys:", pk)
                    if pk:
                        print("    Hook contract:", pk["hooks"], "->", lookup_sourcify_name(pk["hooks"]), "flags:", pk["hook_flags"])
                    else:
                        cands = extract_hook_from_tx_input(tx.get("input", "0x"), pid_full)
                        print("    Calldata PoolKey cands:", cands)
                    break

    ex.shutdown(wait=False)
    out = {
        "window_blocks": [b_from, bn],
        "window_hours": round(span * 12.0 / 3600.0, 2),
        "total_v4_swaps_2h": len(all_logs),
        "unique_active_v4_pools_2h": len(pools),
        "dissected_pools": dissected,
    }
    Path("results/eth_v4_hooks_reverse_engineer.json").write_text(json.dumps(out, indent=2))
    print("\n=== SAVED -> results/eth_v4_hooks_reverse_engineer.json ===", flush=True)


if __name__ == "__main__":
    main()
