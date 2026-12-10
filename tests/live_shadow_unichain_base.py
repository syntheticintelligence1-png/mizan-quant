"""Read-Only No-Broadcast Live Mainnet Shadow Validation for Project MIZAN Engine 2 (Rust).

Uses batched JSON-RPC (2 requests per chain, rate-limit friendly) across 10 consecutive live blocks
on Unichain Mainnet (chain 130) and Base Mainnet (chain 8453) plus live HyperEVM 0x808 spotPx
precompile reads (ZERO transactions signed or broadcast).
"""
from __future__ import annotations

import json
import subprocess
import time
import urllib.request
from pathlib import Path

SWAP_TOPIC0 = "0x40e9cecb9f5f1f1c5b9c97dec2917b7ee92e57ba5563708daca94dd84ad7112f"  # Uniswap v4 Swap(...)


def rpc_post(url: str, payload: dict | list) -> dict | list:
    req = urllib.request.Request(
        url,
        data=json.dumps(payload).encode(),
        headers={"Content-Type": "application/json", "User-Agent": "mizan-shadow/1.0"},
    )
    with urllib.request.urlopen(req, timeout=15) as r:
        return json.loads(r.read().decode())


def probe_chain_window(
    name: str, url: str, pool_manager: str, end_block: int, n_blocks: int = 10, eth_usd: float = 3000.0
) -> dict:
    start_block = end_block - n_blocks + 1
    logs_res = rpc_post(
        url,
        {
            "jsonrpc": "2.0",
            "id": 1,
            "method": "eth_getLogs",
            "params": [{
                "fromBlock": hex(start_block),
                "toBlock": hex(end_block),
                "address": pool_manager,
                "topics": [SWAP_TOPIC0],
            }],
        },
    )
    swaps = logs_res.get("result", []) if isinstance(logs_res, dict) and isinstance(logs_res.get("result"), list) else []
    time.sleep(0.35)

    # Single batched JSON-RPC request for all n_blocks
    batch = [
        {"jsonrpc": "2.0", "id": i + 1, "method": "eth_getBlockByNumber", "params": [hex(bn), True]}
        for i, bn in enumerate(range(start_block, end_block + 1))
    ]
    blk_res = rpc_post(url, batch)
    if not isinstance(blk_res, list):
        blk_res = [blk_res]

    tx_counts = []
    base_fees_gwei = []
    max_tips_gwei = []
    est_builder_rent_usd = []
    for item in blk_res:
        blk = (item.get("result") or {}) if isinstance(item, dict) else {}
        if not blk:
            continue
        bf = int(blk.get("baseFeePerGas", "0x0"), 16)
        txs = blk.get("transactions", [])
        tx_counts.append(len(txs))
        base_fees_gwei.append(bf / 1e9)
        tips = [max(0, int(tx.get("gasPrice", "0x0"), 16) - bf) for tx in txs]
        mt = max(tips) if tips else 0
        max_tips_gwei.append(mt / 1e9)
        # Observed top-of-block priority-fee rent for a 220k-gas multi-venue atomic arb tx
        est_builder_rent_usd.append((mt * 220_000 / 1e18) * eth_usd)

    return {
        "chain": name,
        "rpc_url": url,
        "pool_manager": pool_manager,
        "block_range": [start_block, end_block],
        "blocks_sampled": len(tx_counts),
        "v4_swap_events": len(swaps),
        "total_txs": sum(tx_counts),
        "median_base_fee_gwei": float(sorted(base_fees_gwei)[len(base_fees_gwei) // 2]) if base_fees_gwei else 0.0,
        "median_max_tip_gwei": float(sorted(max_tips_gwei)[len(max_tips_gwei) // 2]) if max_tips_gwei else 0.0,
        "max_observed_tip_gwei": float(max(max_tips_gwei)) if max_tips_gwei else 0.0,
        "max_priority_rent_220k_usd": float(max(est_builder_rent_usd)) if est_builder_rent_usd else 0.0,
    }


def probe_hyperevm_precompiles() -> dict:
    url = "https://rpc.hyperliquid.xyz/evm"
    bn = int(rpc_post(url, {"jsonrpc": "2.0", "id": 1, "method": "eth_blockNumber", "params": []})["result"], 16)
    spot_addr = "0x0000000000000000000000000000000000000808"
    batch = [
        {"jsonrpc": "2.0", "id": i + 1, "method": "eth_call", "params": [{"to": spot_addr, "data": "0x" + idx.to_bytes(32, "big").hex()}, "latest"]}
        for i, idx in enumerate((0, 1, 3, 107, 142))
    ]
    res_list = rpc_post(url, batch)
    prices = {}
    for idx, item in zip((0, 1, 3, 107, 142), res_list):
        raw = item.get("result", "0x") if isinstance(item, dict) else "0x"
        prices[str(idx)] = int(raw, 16) if raw and raw != "0x" else 0
    return {"chain": "HyperEVM", "rpc_url": url, "block": bn, "spotPx_0x808_raw": prices}


def run_live_shadow_validation() -> dict:
    t0 = time.perf_counter()
    uni = probe_chain_window("Unichain", "https://mainnet.unichain.org", "0x1F98400000000000000000000000000000000004", 66182627, 10)
    time.sleep(0.5)
    try:
        base = probe_chain_window("Base", "https://mainnet.base.org", "0x498581fF718922c3f8e6A244956aF099B2652b2b", 68703059, 10)
    except Exception as e:
        base = {"chain": "Base", "status": f"rate_limited_public_rpc: {type(e).__name__}: {e}"}
    he = probe_hyperevm_precompiles()

    rust_out = subprocess.check_output(
        ["/home/user/.cargo/bin/cargo", "run", "--release"],
        cwd="rust_engine2",
        text=True,
        stderr=subprocess.DEVNULL,
    ).strip()

    report = {
        "mode": "read_only_no_broadcast_live_shadow",
        "elapsed_s": round(time.perf_counter() - t0, 2),
        "unichain_10blk": uni,
        "base_10blk": base,
        "hyperevm_live_0x808": he,
        "rust_release_smoke": rust_out,
        "scope_note": "Read-only no-broadcast live telemetry over Unichain/Base PoolManager blocks + live HyperEVM 0x808 spotPx precompile. Full live non-convex pool-reserve decoding across specific third-party v4 hook contracts still requires a dedicated tycho-simulation / archive-RPC indexer.",
    }
    Path("results").mkdir(exist_ok=True)
    Path("results/live_shadow_report.json").write_text(json.dumps(report, indent=2))
    print(json.dumps(report, indent=2))
    return report


if __name__ == "__main__":
    run_live_shadow_validation()
