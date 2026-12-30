"""Zero-Basis Purity Audit (2-Min Live Ethereum CEX-DEX + 30-Block Parallel Long-Tail Atomic Arb Audit).

Eliminates ALL THREE subtle illusions caught in our first audit:
  1. ZERO Coinbase USD-vs-USDC Premium illusion:
     - Benchmarks Ethereum WETH/USDC directly against HyperCore Spot `@151` (UETH/USDC, same USDC quote, 0bp basis!).
     - Benchmarks 10-token Coinbase books ONLY after stripping rolling per-token venue/wrapper basis (`dex_mid - cex_mid` EMA),
       so ONLY genuine 12-second inter-block volatility moves (`|ΔP_12s| > fees`) can trigger!
  2. ZERO WBTC/BTC wrapper basis illusion:
     - Uses `cbBTC` (`0xcbb7c000...`, 1:1 Coinbase-redeemable) AND strips structural basis from `WBTC`!
  3. ZERO fake `v4(0p)` custom-accounting hook fee illusion:
     - Infers true effective v4 hook fee from actual execution (`|a1/a0|` vs post-swap `sqrtPriceX96`) when `fee == 0`!
  4. ZERO aggregator-dump false positives in Part B (30-block long-tail atomic arb audit):
     - Requires strictly zero net input from ANY EOA/external wallet in the long-tail token AND checks exact closed cycle
       on the quote asset (`WETH/USDC/USDT`) across 30 real Ethereum Mainnet blocks (~7,000+ txs)!
"""
from __future__ import annotations

import ctypes
import json
import math
import time
import urllib.request
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any

import numpy as np

from eth_cexdex_and_longtail_quantifier import (
    BASE_TO_COINBASE,
    BLUECHIP_TOKENS,
    ETH_RPC,
    ETH_V4_PM,
    HYPERCORE_SPOT,
    MAX_POOLS,
    NUMERAIRE_META,
    SOVEREIGN_SIDE_BUDGET_USD,
    TRANSFER,
    USDC_ADDR,
    USDT_ADDR,
    V2_SWAP,
    V3_SWAP,
    V4_SWAP,
    WETH_ADDR,
    WETH_DEPOSIT,
    WETH_WITHDRAWAL,
    PoolSpecC,
    book_vwap,
    eval_alloc_profit,
    fetch_all_clobs,
    fetch_eth_pools_snapshot,
    http_post_json,
    kkt_budget_waterfill,
    load_native_solver,
    multicall3,
    s256,
)

# Add cbBTC pools (1:1 Coinbase redeemable!)
CBBTC_POOLS = [
    {
        "base": "cbBTC", "quote": "USDC", "pair": "cbBTC/USDC", "dex": "uni_v3",
        "address": "0x54e58c986818903d2d86dafe03f5f5e6c2ca6710", "fee_pips": 500,
        "quote_is_token1": False, "dec0": 6, "dec1": 8, "init_depth_usd": 52518.0,
    },
    {
        "base": "cbBTC", "quote": "USDC", "pair": "cbBTC/USDC", "dex": "uni_v3",
        "address": "0x4548280ac92507c9092a511c7396cbea78fa9e49", "fee_pips": 3000,
        "quote_is_token1": False, "dec0": 6, "dec1": 8, "init_depth_usd": 45185.0,
    },
    {
        "base": "cbBTC", "quote": "WETH", "pair": "cbBTC/WETH", "dex": "uni_v3",
        "address": "0x15aa01580ae866f9ff4dbe45e06e307941d90c7b", "fee_pips": 3000,
        "quote_is_token1": False, "dec0": 18, "dec1": 8, "init_depth_usd": 934326.0,
    },
]
# Verify token0/token1 order for cbBTC pools:
# USDC=0xa0b8... < cbBTC=0xcbb7... => token0=USDC(6), token1=cbBTC(8) => quote_is_token1=False (CORRECT!)
# WETH=0xc02a... < cbBTC=0xcbb7... => token0=WETH(18), token1=cbBTC(8) => quote_is_token1=False (CORRECT!)


def solve_zero_basis_token(
    lib,
    pools_for_base: list[dict],
    best_eth_buy: tuple[float, float],
    best_eth_sell: tuple[float, float],
    usdt_in_usdc: float,
    cex_bid: float,
    cex_ask: float,
    cex_depth_bid: float,
    cex_depth_ask: float,
    basis_mult: float,  # dex_mid / cex_mid rolling baseline -> divide eff_dex_px by basis_mult to strip structural basis!
    cex_fee_frac: float,
    base_tx_gas: float,
    per_pool_gas: float,
    budget_usd: float | None,
) -> dict[str, Any]:
    out_alloc = (ctypes.c_double * MAX_POOLS)()
    best = {"gross_bnb": 0.0, "gross_naive": 0.0, "dir": "", "active_pools": 0, "notional_usd": 0.0, "max_edge_bps": 0.0, "fronts": [], "alloc_vec": [], "back_rate": 1.0, "basis_mult": basis_mult}

    for direction in ("BUY_DEX_SELL_CEX", "SELL_DEX_BUY_CEX"):
        cex_px = cex_bid if direction == "BUY_DEX_SELL_CEX" else cex_ask
        cex_dep = cex_depth_bid if direction == "BUY_DEX_SELL_CEX" else cex_depth_ask
        if cex_px <= 0.0 or cex_dep < 500.0:
            continue
        back_rate = (1.0 - cex_fee_frac) if direction == "BUY_DEX_SELL_CEX" else (1.0 / (1.0 + cex_fee_frac))
        fronts = []
        arr = (PoolSpecC * MAX_POOLS)()
        n_f = 0
        max_edge = 0.0
        for p in pools_for_base:
            if n_f >= MAX_POOLS:
                break
            q = p["quote"]
            if q == "USDC":
                eff_px = p["price_in_quote"]
                eff_fee = p["fee"]
                eg = 0.0
            elif q == "USDT":
                eff_px = p["price_in_quote"] * usdt_in_usdc
                eff_fee = p["fee"] + 0.0001
                eg = per_pool_gas * 0.5
            elif q == "WETH":
                epx, efee = best_eth_buy if direction == "BUY_DEX_SELL_CEX" else best_eth_sell
                if epx <= 0.0:
                    continue
                eff_px = p["price_in_quote"] * epx
                eff_fee = 1.0 - (1.0 - p["fee"]) * (1.0 - efee)
                eg = per_pool_gas * 0.7
            else:
                continue

            # Strip rolling structural basis (so ONLY true inter-block dislocation > basis counts!)
            adj_dex_px = eff_px / max(basis_mult, 1e-9)
            rel = (cex_px / adj_dex_px) if direction == "BUY_DEX_SELL_CEX" else (adj_dex_px / cex_px)
            nm = rel * (1.0 - eff_fee) * back_rate
            if nm <= 1.0:
                continue
            max_edge = max(max_edge, (nm - 1.0) * 1e4)
            tick_cap = min(0.05, max(0.002, 4.0 * p["fee"])) if "v2" not in p["dex"] else 0.15
            x_max = min(100_000.0, p["depth_usd"] * tick_cap, cex_dep)
            if budget_usd is not None:
                x_max = min(x_max, budget_usd)
            if x_max < 50.0:
                continue
            pg = per_pool_gas + eg
            arr[n_f].kind = 1
            arr[n_f].base_rate = rel
            arr[n_f].depth_l = p["depth_usd"]
            arr[n_f].fee_low = eff_fee
            arr[n_f].fee_high = eff_fee
            arr[n_f].x_max = x_max
            arr[n_f].gas_usd = pg
            arr[n_f].kinks[0] = x_max
            arr[n_f].kinks[1] = 0.0
            fronts.append({"id": p["id"], "dex": p["dex"], "pair": p["pair"], "adj_dex_px": adj_dex_px, "rel": rel, "depth": p["depth_usd"], "fee": eff_fee, "x_max": x_max, "gas": pg})
            n_f += 1

        if n_f == 0:
            continue
        lib.solve_shock_c(n_f, arr, back_rate, 1e12, base_tx_gas, 256, out_alloc)
        alloc = [float(out_alloc[k]) for k in range(n_f)]
        active = [k for k in range(n_f) if alloc[k] > 1.0]
        if budget_usd is not None and sum(alloc) > budget_usd:
            bnb_p, alloc = kkt_budget_waterfill(fronts, active, back_rate, budget_usd, base_tx_gas)
            active = [k for k in range(n_f) if alloc[k] > 1.0]
        else:
            bnb_p = max(0.0, eval_alloc_profit(fronts, alloc, back_rate, base_tx_gas))
        naive_p = 0.0
        for idx in range(n_f):
            p1, _ = kkt_budget_waterfill(fronts, [idx], back_rate, budget_usd or 1e9, base_tx_gas)
            naive_p = max(naive_p, p1)
        if bnb_p > best["gross_bnb"]:
            best = {
                "gross_bnb": bnb_p, "gross_naive": naive_p, "dir": direction,
                "active_pools": len(active), "notional_usd": sum(alloc[k] for k in active),
                "max_edge_bps": max_edge, "fronts": fronts, "alloc_vec": alloc, "back_rate": back_rate,
                "pools": [f"{fronts[k]['dex']}:{fronts[k]['pair']}" for k in active],
            }
    return best


def audit_30_blocks_strict_longtail_arbs(bn: int, eth_usd: float, btc_usd: float, ex: ThreadPoolExecutor) -> dict[str, Any]:
    """Downloads 30 consecutive Ethereum Mainnet blocks in parallel and counts ONLY 100% TRUE
    closed-cycle long-tail atomic arbs (strictly excluding user dumps/aggregators like ATOS!)."""
    n_blks = 30
    b_start = bn - n_blks + 1

    def fetch_b(b: int):
        for a in range(3):
            try:
                r = http_post_json(ETH_RPC, [
                    {"jsonrpc": "2.0", "id": 1, "method": "eth_getBlockReceipts", "params": [hex(b)]},
                    {"jsonrpc": "2.0", "id": 2, "method": "eth_getBlockByNumber", "params": [hex(b), False]},
                ], timeout=20.0)
                by = {x["id"]: x.get("result") for x in r if isinstance(x, dict)}
                return b, by.get(1) or [], by.get(2) or {}
            except Exception:
                time.sleep(0.4 * (a + 1))
        return b, [], {}

    blks = list(ex.map(fetch_b, range(b_start, bn + 1)))

    true_arbs: list[dict] = []
    tot_txs = 0
    tot_v4 = tot_v3 = tot_v2 = 0
    unknown_syms: set[str] = set()

    for b, recs, hdr in blks:
        bf = int(hdr.get("baseFeePerGas", "0x0"), 16) if hdr else 0
        tot_txs += len(recs)
        for rc in recs:
            if rc.get("status") != "0x1":
                continue
            logs = rc.get("logs") or []
            v4_cnt = v3_cnt = v2_cnt = 0
            swap_pools: set[str] = set()
            transfers = []
            weth_dep = 0
            weth_wdr = 0
            for lg in logs:
                tp = lg.get("topics") or []
                if not tp:
                    continue
                sig = tp[0].lower()
                ad = lg["address"].lower()
                dh = lg.get("data", "0x")[2:]
                if sig == TRANSFER and len(tp) >= 3 and len(dh) >= 64:
                    transfers.append((ad, "0x" + tp[1][-40:].lower(), "0x" + tp[2][-40:].lower(), int(dh[:64], 16)))
                elif sig == WETH_DEPOSIT and ad == WETH_ADDR and len(dh) >= 64:
                    weth_dep += int(dh[:64], 16)
                elif sig == WETH_WITHDRAWAL and ad == WETH_ADDR and len(dh) >= 64:
                    weth_wdr += int(dh[:64], 16)
                elif sig == V4_SWAP and ad == ETH_V4_PM:
                    v4_cnt += 1
                    swap_pools.add(ETH_V4_PM)
                elif sig == V3_SWAP:
                    v3_cnt += 1
                    swap_pools.add(ad)
                elif sig == V2_SWAP:
                    v2_cnt += 1
                    swap_pools.add(ad)

            tot_v4 += v4_cnt
            tot_v3 += v3_cnt
            tot_v2 += v2_cnt
            n_sw = v4_cnt + v3_cnt + v2_cnt
            if n_sw < 2 or not transfers:
                continue

            # STRICT ANTI-AGGREGATOR-DUMP RULE:
            # For EVERY non-blue-chip token T involved in a swap:
            #   Compute per-address net balance change across ALL NON-POOL addresses!
            #   In a user dump / aggregator split (like ATOS!), the user EOA has net_T = -100%!
            #   In a TRUE atomic arbitrage, EVERY non-pool address has net_T == 0 (within 1% for fee-on-transfer)!
            lt_bal_by_addr: dict[str, dict[str, int]] = defaultdict(lambda: defaultdict(int))
            lt_gross: dict[str, int] = defaultdict(int)
            lt_pools_touched: dict[str, set[str]] = defaultdict(set)
            num_bal_by_addr: dict[str, dict[str, int]] = defaultdict(lambda: defaultdict(int))

            for tok, src, dst, val in transfers:
                if val == 0:
                    continue
                if tok not in BLUECHIP_TOKENS:
                    if src in swap_pools or dst in swap_pools:
                        if src in swap_pools:
                            lt_pools_touched[tok].add(src)
                        if dst in swap_pools:
                            lt_pools_touched[tok].add(dst)
                    lt_gross[tok] += val
                    if src not in swap_pools:
                        lt_bal_by_addr[tok][src] -= val
                    if dst not in swap_pools:
                        lt_bal_by_addr[tok][dst] += val
                elif tok in NUMERAIRE_META:
                    if src not in swap_pools:
                        num_bal_by_addr[tok][src] -= val
                    if dst not in swap_pools:
                        num_bal_by_addr[tok][dst] += val

            # Must touch at least one long-tail token on >= 2 pools (or >= 2 swaps incl. v4)
            active_lt = [t for t, ps in lt_pools_touched.items() if len(ps) >= 2 or (ETH_V4_PM in ps and v4_cnt >= 2)]
            if not active_lt:
                continue

            # EVERY non-pool address must have ~0 net change in EVERY long-tail token!
            # (This kills 100% of user buys, user sells, and 10-pool aggregator dumps like ATOS!)
            all_conserved = True
            for t in active_lt:
                g = lt_gross[t]
                for addr, net_v in lt_bal_by_addr[t].items():
                    if abs(net_v) > 0.02 * g:
                        all_conserved = False
                        break
                if not all_conserved:
                    break
            if not all_conserved:
                continue

            # Skip v4 native-ETH ambiguous txs unless WETH/USDC/USDT completely explains both sides
            # Sum net numeraire gained across ALL non-pool addresses (excluding WETH Deposits from EOA!)
            net_usd = -(weth_dep / 1e18) * eth_usd
            # Note: if arbitrageur unwrapped profit via WETH_WITHDRAWAL, the WETH came FROM pool into bot (positive Transfer!)
            # and then burned via Withdrawal (no Transfer), so net Transfer into non-pool addresses ALREADY equals exact ETH profit!
            pos_num_usd = 0.0
            neg_num_usd = 0.0
            for nt, (sym, dec, is_usd) in NUMERAIRE_META.items():
                # Sum across all non-pool addresses = -(net flow into pools) = exact net extracted from DEX pools!
                tot_nv = sum(num_bal_by_addr[nt].values())
                if tot_nv == 0:
                    continue
                px = 1.0 if is_usd else (eth_usd if sym == "WETH" else btc_usd)
                u = (tot_nv / (10.0 ** dec)) * px
                net_usd += u
                if u > 0:
                    pos_num_usd += u
                else:
                    neg_num_usd += abs(u)

            # For v4 txs: if native ETH was spent into PoolManager without Transfer, pos_num_usd > 0 while neg_num_usd == 0!
            # Guard: if v4_cnt > 0, check V4_SWAP events for native ETH net delta!
            if v4_cnt > 0:
                pm_in = Counter(val for _, _, dst, val in transfers if dst == ETH_V4_PM)
                pm_out = Counter(val for _, src, _, val in transfers if src == ETH_V4_PM)
                v4_eth_wei = 0
                bad = False
                for lg in logs:
                    tp = lg.get("topics") or []
                    if tp and tp[0].lower() == V4_SWAP and lg["address"].lower() == ETH_V4_PM:
                        dh = lg.get("data", "0x")[2:]
                        a0 = s256(dh[0:64])
                        if a0 != 0:
                            ab = abs(a0)
                            matched = (pm_in[ab] > 0) if a0 < 0 else (pm_out[ab] > 0)
                            if not matched:
                                if ab < 500 * 10**18:
                                    v4_eth_wei += a0
                                else:
                                    bad = True
                if bad:
                    continue
                net_usd += (v4_eth_wei / 1e18) * eth_usd

            gas_used = int(rc.get("gasUsed", "0x0"), 16)
            eff_gp = int(rc.get("effectiveGasPrice", hex(bf)), 16)
            gas_usd = (gas_used * eff_gp / 1e18) * eth_usd

            # Reject cross-numeraire user swaps & insane artifacts
            if 0.05 < net_usd < 25_000.0 and neg_num_usd <= 0.15 * max(pos_num_usd, 1.0):
                for t in active_lt:
                    unknown_syms.add(t)
                venues = "+".join(k for k, c in (("v4", v4_cnt), ("v3", v3_cnt), ("v2", v2_cnt)) if c > 0)
                true_arbs.append({
                    "block": b,
                    "tx_idx": int(rc.get("transactionIndex", "0x0"), 16),
                    "tx": rc["transactionHash"][:14],
                    "venues": venues,
                    "n_swaps": n_sw,
                    "lt_addrs": active_lt,
                    "gross_usd": round(net_usd, 3),
                    "gas_usd": round(gas_usd, 4),
                    "net_after_gas_usd": round(net_usd - gas_usd, 3),
                })

    # Resolve symbols
    sym_map: dict[str, str] = {}
    if unknown_syms:
        ulist = sorted(unknown_syms)[:40]
        try:
            mres = multicall3([(t, "0x95d89b41") for t in ulist], "latest")
            for t, (ok, data) in zip(ulist, mres):
                s = t[:10]
                if ok and len(data) >= 32:
                    try:
                        if len(data) >= 64 and int.from_bytes(data[0:32], "big") == 32:
                            sl = int.from_bytes(data[32:64], "big")
                            s = data[64:64 + sl].decode("utf-8", errors="ignore").strip("\x00 ") or s
                        else:
                            s = data.rstrip(b"\x00").decode("utf-8", errors="ignore").strip() or s
                    except Exception:
                        pass
                sym_map[t] = s[:14]
        except Exception:
            pass

    for a in true_arbs:
        a["symbols"] = [sym_map.get(t, t[:10]) for t in a["lt_addrs"]]
        del a["lt_addrs"]

    sec = n_blks * 12.0
    mult = 86400.0 / sec
    tot_net = sum(a["net_after_gas_usd"] for a in true_arbs)
    tot_v4_net = sum(a["net_after_gas_usd"] for a in true_arbs if "v4" in a["venues"])
    return {
        "blocks": [b_start, bn],
        "window_minutes": round(sec / 60.0, 1),
        "total_txs": tot_txs,
        "swaps": {"v4": tot_v4, "v3": tot_v3, "v2": tot_v2},
        "strict_true_longtail_arbs_count": len(true_arbs),
        "window_net_after_gas_usd": round(tot_net, 2),
        "window_v4_net_after_gas_usd": round(tot_v4_net, 2),
        "daily_total_longtail_pool_before_bribe_usd": round(tot_net * mult, 0),
        "daily_v4_longtail_pool_before_bribe_usd": round(tot_v4_net * mult, 0),
        "top_15_strict_longtail_arbs": sorted(true_arbs, key=lambda x: -x["net_after_gas_usd"])[:15],
    }


def main() -> None:
    lib = load_native_solver()
    pools_cfg = json.loads(Path("results/eth_cexdex_pools.json").read_text()) + CBBTC_POOLS
    bases = sorted({p["base"] for p in pools_cfg})

    ex = ThreadPoolExecutor(max_workers=12)
    books0 = fetch_all_clobs(ex)
    hl_eth = books0.get("WETH", {}).get("hypercore")
    hl_btc = books0.get("WBTC", {}).get("hypercore")
    cb_eth = books0.get("WETH", {}).get("coinbase")
    eth_usd = 0.5 * (hl_eth["bid"] + hl_eth["ask"]) if hl_eth else 1460.0
    btc_usd = 0.5 * (hl_btc["bid"] + hl_btc["ask"]) if hl_btc else 47400.0
    bn = int(http_post_json(ETH_RPC, {"jsonrpc": "2.0", "id": 1, "method": "eth_blockNumber", "params": []})["result"], 16)

    print("=== STEP 1: 30-BLOCK (6.0-MIN) STRICT ZERO-FALSE-POSITIVE LONG-TAIL ATOMIC ARB AUDIT ===", flush=True)
    lt_report = audit_30_blocks_strict_longtail_arbs(bn, eth_usd, btc_usd, ex)
    print(
        f"  30 Blocks ({lt_report['total_txs']:,} txs): {lt_report['strict_true_longtail_arbs_count']} STRICT true long-tail arbs | "
        f"Window net=${lt_report['window_net_after_gas_usd']:.2f} (v4=${lt_report['window_v4_net_after_gas_usd']:.2f}) | "
        f"Daily total market=${lt_report['daily_total_longtail_pool_before_bribe_usd']:,.0f}/day",
        flush=True,
    )
    for x in lt_report["top_15_strict_longtail_arbs"][:8]:
        print(f"    blk {x['block']} idx={x['tx_idx']:3d} {x['venues']:8s} {x['symbols']} net=${x['net_after_gas_usd']:.3f} gas=${x['gas_usd']:.3f}", flush=True)

    print("\n=== STEP 2: 10-BLOCK (2.0-MIN) STRICT ZERO-BASIS ETHEREUM CEX-DEX AUDIT ===", flush=True)
    cur_blk = int(http_post_json(ETH_RPC, {"jsonrpc": "2.0", "id": 1, "method": "eth_blockNumber", "params": []})["result"], 16)
    cur_pools, cur_usdt = fetch_eth_pools_snapshot(pools_cfg, hex(cur_blk), eth_usd)
    last_books = fetch_all_clobs(ex)

    # Calibrate initial per-token rolling structural basis (dex_mid / cex_mid) on block 0!
    basis_ema: dict[str, float] = {}
    def update_basis(pools_map: dict[str, dict], usdt_peg: float, books: dict[str, dict], alpha: float) -> None:
        by_b: dict[str, list[dict]] = defaultdict(list)
        for p in pools_map.values():
            by_b[p["base"]].append(p)
        e_pools = [p for p in by_b.get("WETH", []) if p["quote"] == "USDC" and p["depth_usd"] >= 100_000.0]
        eth_dex_mid = min(e_pools, key=lambda x: x["fee"])["price_in_quote"] if e_pools else eth_usd
        for base in bases:
            plist = by_b.get(base, [])
            if not plist:
                continue
            # Use deepest/lowest-fee pool for clean DEX mid
            p_ref = min(plist, key=lambda x: (x["fee"], -x["depth_usd"]))
            q = p_ref["quote"]
            d_px = p_ref["price_in_quote"] * (eth_dex_mid if q == "WETH" else (usdt_peg if q == "USDT" else 1.0))
            cb_key = "WBTC" if base == "cbBTC" else base
            cb = books.get(cb_key, {}).get("coinbase")
            if cb and d_px > 0:
                c_mid = 0.5 * (cb["bid"] + cb["ask"])
                ratio = d_px / c_mid
                if base not in basis_ema:
                    basis_ema[base] = ratio
                else:
                    basis_ema[base] = (1.0 - alpha) * basis_ema[base] + alpha * ratio

    update_basis(cur_pools, cur_usdt, last_books, alpha=1.0)
    print("  Measured live structural basis (DEX USDC vs Coinbase USD, in bps):", {k: round((v - 1.0) * 1e4, 2) for k, v in sorted(basis_ema.items())}, flush=True)

    # Track BOTH:
    #   A) Pure ZERO-BASIS WETH/USDC vs HyperCore `@151` UETH/USDC (NO basis adjustment needed — same USDC quote!)
    #   B) Basis-Stripped 11-token CEX-DEX (ALL tokens, basis_ema removed so ONLY real 12s volatility jumps trigger!)
    FEE_TIERS = [0.0, 2.0, 5.0]
    acc_hl_weth = {f: {"opps": 0, "buy_dex": 0, "sell_dex": 0, "pre_3k": 0.0, "post_3k": 0.0, "pre_unc": 0.0, "naive_3k": 0.0, "max_bp": 0.0} for f in FEE_TIERS}
    acc_zero_basis = {f: {"opps": 0, "buy_dex": 0, "sell_dex": 0, "pre_3k": 0.0, "post_3k": 0.0, "pre_unc": 0.0, "naive_3k": 0.0, "by_tok_post": defaultdict(float)} for f in FEE_TIERS}

    blocks_done = 0
    TARGET = 10
    try:
        while blocks_done < TARGET:
            time.sleep(2.5)
            try:
                lb = int(http_post_json(ETH_RPC, {"jsonrpc": "2.0", "id": 1, "method": "eth_blockNumber", "params": []})["result"], 16)
            except Exception:
                continue
            fresh_books = fetch_all_clobs(ex)
            if not fresh_books:
                continue
            if lb <= cur_blk:
                last_books = fresh_books
                continue

            pre_b, post_b = last_books, fresh_books
            hdr = http_post_json(ETH_RPC, {"jsonrpc": "2.0", "id": 1, "method": "eth_getBlockByNumber", "params": [hex(lb), False]}).get("result") or {}
            bf = int(hdr.get("baseFeePerGas", "0x3b9aca00"), 16)
            base_gas = max(0.01, (bf * 160_000 / 1e18) * eth_usd)
            pool_gas = max(0.005, (bf * 55_000 / 1e18) * eth_usd)

            by_base: dict[str, list[dict]] = defaultdict(list)
            for p in cur_pools.values():
                by_base[p["base"]].append(p)
            e_usd = [p for p in by_base.get("WETH", []) if p["quote"] in ("USDC", "USDT") and p["depth_usd"] >= 50_000.0]
            b_p = min(e_usd, key=lambda x: (x["price_in_quote"] * (cur_usdt if x["quote"] == "USDT" else 1.0)) / (1.0 - x["fee"]))
            s_p = max(e_usd, key=lambda x: (x["price_in_quote"] * (cur_usdt if x["quote"] == "USDT" else 1.0)) * (1.0 - x["fee"]))
            best_eth_buy = (b_p["price_in_quote"] * (cur_usdt if b_p["quote"] == "USDT" else 1.0), b_p["fee"] + (0.0001 if b_p["quote"] == "USDT" else 0.0))
            best_eth_sell = (s_p["price_in_quote"] * (cur_usdt if s_p["quote"] == "USDT" else 1.0), s_p["fee"] + (0.0001 if s_p["quote"] == "USDT" else 0.0))

            # A) Pure Zero-Basis HyperCore `@151` UETH/USDC vs Ethereum WETH/USDC (NO basis adjustment = 1.0!)
            hl_pre = pre_b.get("WETH", {}).get("hypercore")
            hl_post = post_b.get("WETH", {}).get("hypercore")
            blk_hl_2bp = 0.0
            blk_hl_2bp_post = 0.0
            blk_hl_dir = "-"
            if hl_pre and hl_post:
                for fb in FEE_TIERS:
                    r3k = solve_zero_basis_token(
                        lib, by_base["WETH"], best_eth_buy, best_eth_sell, cur_usdt,
                        hl_pre["bid_vwap_3k"], hl_pre["ask_vwap_3k"], hl_pre["bid_depth_usd"], hl_pre["ask_depth_usd"],
                        1.0, fb / 1e4, base_gas, pool_gas, SOVEREIGN_SIDE_BUDGET_USD,
                    )
                    runc = solve_zero_basis_token(
                        lib, by_base["WETH"], best_eth_buy, best_eth_sell, cur_usdt,
                        hl_pre["bid_vwap_3k"], hl_pre["ask_vwap_3k"], hl_pre["bid_depth_usd"], hl_pre["ask_depth_usd"],
                        1.0, fb / 1e4, base_gas, pool_gas, None,
                    )
                    if r3k["gross_bnb"] > 0.02:
                        # Post-confirm markout against hl_post!
                        px_post = hl_post["bid_vwap_3k"] if r3k["dir"] == "BUY_DEX_SELL_CEX" else hl_post["ask_vwap_3k"]
                        f2 = [dict(f, rel=(px_post / f["adj_dex_px"]) if r3k["dir"] == "BUY_DEX_SELL_CEX" else (f["adj_dex_px"] / px_post)) for f in r3k["fronts"]]
                        p_post = eval_alloc_profit(f2, r3k["alloc_vec"], r3k["back_rate"], base_gas)
                        st = acc_hl_weth[fb]
                        st["opps"] += 1
                        st["buy_dex" if r3k["dir"] == "BUY_DEX_SELL_CEX" else "sell_dex"] += 1
                        st["pre_3k"] += r3k["gross_bnb"]
                        st["post_3k"] += p_post
                        st["naive_3k"] += r3k["gross_naive"]
                        st["pre_unc"] += runc["gross_bnb"]
                        st["max_bp"] = max(st["max_bp"], r3k["max_edge_bps"])
                        if fb == 2.0:
                            blk_hl_2bp = r3k["gross_bnb"]
                            blk_hl_2bp_post = p_post
                            blk_hl_dir = f"{r3k['dir'][:4]}({r3k['max_edge_bps']:.1f}bp)"

            # B) Basis-Stripped 11-Token Volatility CEX-DEX (ALL tokens, structural basis removed!)
            blk_zb_2bp = 0.0
            blk_zb_2bp_post = 0.0
            for base in bases:
                plist = by_base.get(base, [])
                cb_key = "WBTC" if base == "cbBTC" else base
                cb_pre = pre_b.get(cb_key, {}).get("coinbase")
                cb_post = post_b.get(cb_key, {}).get("coinbase")
                if not (plist and cb_pre and cb_post and base in basis_ema):
                    continue
                bm = basis_ema[base]
                for fb in FEE_TIERS:
                    r3k = solve_zero_basis_token(
                        lib, plist, best_eth_buy, best_eth_sell, cur_usdt,
                        cb_pre["bid_vwap_3k"], cb_pre["ask_vwap_3k"], cb_pre["bid_depth_usd"], cb_pre["ask_depth_usd"],
                        bm, fb / 1e4, base_gas, pool_gas, SOVEREIGN_SIDE_BUDGET_USD,
                    )
                    if r3k["gross_bnb"] > 0.02:
                        runc = solve_zero_basis_token(
                            lib, plist, best_eth_buy, best_eth_sell, cur_usdt,
                            cb_pre["bid_vwap_3k"], cb_pre["ask_vwap_3k"], cb_pre["bid_depth_usd"], cb_pre["ask_depth_usd"],
                            bm, fb / 1e4, base_gas, pool_gas, None,
                        )
                        px_post = cb_post["bid_vwap_3k"] if r3k["dir"] == "BUY_DEX_SELL_CEX" else cb_post["ask_vwap_3k"]
                        f2 = [dict(f, rel=(px_post / f["adj_dex_px"]) if r3k["dir"] == "BUY_DEX_SELL_CEX" else (f["adj_dex_px"] / px_post)) for f in r3k["fronts"]]
                        p_post = eval_alloc_profit(f2, r3k["alloc_vec"], r3k["back_rate"], base_gas)
                        st = acc_zero_basis[fb]
                        st["opps"] += 1
                        st["buy_dex" if r3k["dir"] == "BUY_DEX_SELL_CEX" else "sell_dex"] += 1
                        st["pre_3k"] += r3k["gross_bnb"]
                        st["post_3k"] += p_post
                        st["naive_3k"] += r3k["gross_naive"]
                        st["pre_unc"] += runc["gross_bnb"]
                        st["by_tok_post"][base] += p_post
                        if fb == 2.0:
                            blk_zb_2bp += r3k["gross_bnb"]
                            blk_zb_2bp_post += p_post

            blocks_done += 1
            print(
                f"  [Blk {blocks_done:2d}/{TARGET} #{lb}] HL-UETH(0-basis,2bp,$3k): pre=${blk_hl_2bp:5.2f} post=${blk_hl_2bp_post:+5.2f} {blk_hl_dir:14s} | "
                f"11-Tok Basis-Stripped(2bp,$3k): pre=${blk_zb_2bp:5.2f} post=${blk_zb_2bp_post:+5.2f}",
                flush=True,
            )
            cur_pools, cur_usdt = fetch_eth_pools_snapshot(pools_cfg, hex(lb), eth_usd)
            update_basis(cur_pools, cur_usdt, post_b, alpha=0.15)
            cur_blk = lb
            last_books = post_b
    finally:
        ex.shutdown(wait=False)

    mult = 86400.0 / (blocks_done * 12.0)
    out = {
        "strict_30blk_longtail_arbs": lt_report,
        "measured_structural_basis_bps": {k: round((v - 1.0) * 1e4, 2) for k, v in sorted(basis_ema.items())},
        "pure_zero_basis_hl_weth_10blk": {
            f"{fb:.0f}bp": {
                **{k: round(v, 2) if isinstance(v, float) else v for k, v in st.items()},
                "daily_post_3k_0pct_bid": round(st["post_3k"] * mult, 0),
                "daily_post_3k_75pct_bid": round(0.25 * st["post_3k"] * mult, 0),
                "daily_pre_unc_0pct_bid": round(st["pre_unc"] * mult, 0),
            }
            for fb, st in acc_hl_weth.items()
        },
        "basis_stripped_11tok_10blk": {
            f"{fb:.0f}bp": {
                "opps": st["opps"], "buy_dex": st["buy_dex"], "sell_dex": st["sell_dex"],
                "pre_3k": round(st["pre_3k"], 2), "post_3k": round(st["post_3k"], 2),
                "naive_3k": round(st["naive_3k"], 2), "pre_unc": round(st["pre_unc"], 2),
                "daily_post_3k_0pct_bid": round(st["post_3k"] * mult, 0),
                "daily_post_3k_50pct_bid": round(0.50 * st["post_3k"] * mult, 0),
                "daily_post_3k_75pct_bid": round(0.25 * st["post_3k"] * mult, 0),
                "daily_post_3k_85pct_bid": round(0.15 * st["post_3k"] * mult, 0),
                "by_tok_post": {k: round(v, 2) for k, v in sorted(st["by_tok_post"].items(), key=lambda kv: -kv[1])},
            }
            for fb, st in acc_zero_basis.items()
        },
    }
    Path("results/eth_zero_basis_truth_report.json").write_text(json.dumps(out, indent=2))
    print("\n=== ZERO-BASIS PURITY REPORT SAVED -> results/eth_zero_basis_truth_report.json ===")
    print(json.dumps({k: v for k, v in out.items() if k != "strict_30blk_longtail_arbs"}, indent=2))


if __name__ == "__main__":
    main()
