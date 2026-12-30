#!/usr/bin/env python3
"""
Fetch exact pre-trade (block B - 1) Ethereum Mainnet states for all 42 MIZAN v3.1 canary fills
using a single Multicall3.aggregate3 eth_call per block + eth_getTransactionReceipt:
  - MIZAN v3.1 pool pre-swap slot0 & liquidity (via StateView)
  - Competing Venue 1: Uniswap v3 1bp WETH/USDC (0xE0554a476A092703abdB3Ef35c80e0D76d32939F)
  - Competing Venue 2: Uniswap v3 5bp WETH/USDC (0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640)
  - Competing Venue 3: Canonical Uniswap v4 5bp ETH/USDC (0x72331fcb...)
  - Actual tx receipt effectiveGasPrice and parent-tx max USDC Transfer
Zero look-ahead bias: all pool states are queried strictly at block B - 1.
"""
import json, os, time, urllib.request

RPCS = [
    os.environ.get("ETH_RPC_URL", "").strip(),
    "https://eth.drpc.org",
    "https://mainnet.gateway.tenderly.co",
    "https://ethereum-rpc.publicnode.com",
]
RPCS = [r for r in RPCS if r]

MULTICALL3 = "0xcA11bde05977b3631167028862bE2a173976CA11"
STATE_VIEW = "0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227"
MIZAN_PID = "926062d8c7bf7ecaf7bc63af31e3d4c5f524e578f9fb76c2c6946b56ac113dcd"
CANON_V4_PID = "72331fcb696b0151904c03584b66dc8365bc63f8a144d89a773384e3a579ca73"
V3_1BP = "0xE0554a476A092703abdB3Ef35c80e0D76d32939F"
V3_5BP = "0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640"
USDC = "0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48"
TRANSFER_TOPIC = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"


def encode_aggregate3(calls):
    """ABI-encode Multicall3.aggregate3((address target, bool allowFailure, bytes callData)[]) -> selector 0x82ad56cb."""
    n = len(calls)
    # Offset to array = 0x20; array length = n; then n tuple offsets, then n tuples
    head = [f"{0x20:064x}", f"{n:064x}"]
    encoded_tuples = []
    for target, calldata_hex in calls:
        raw = bytes.fromhex(calldata_hex[2:] if calldata_hex.startswith("0x") else calldata_hex)
        padded_len = ((len(raw) + 31) // 32) * 32
        padded = raw + b"\x00" * (padded_len - len(raw))
        tup = (
            f"{int(target, 16):064x}"
            + f"{0:064x}"          # allowFailure = false
            + f"{0x60:064x}"       # offset to bytes inside tuple
            + f"{len(raw):064x}"
            + padded.hex()
        )
        encoded_tuples.append(tup)
    # Offsets relative to start of tuple array elements
    offset = n * 32
    offsets = []
    for t in encoded_tuples:
        offsets.append(f"{offset:064x}")
        offset += len(t) // 2
    return "0x82ad56cb" + "".join(head) + "".join(offsets) + "".join(encoded_tuples)


def decode_aggregate3(hex_res):
    """Decode (bool success, bytes returnData)[] from Multicall3.aggregate3."""
    b = bytes.fromhex(hex_res[2:])
    arr_off = int.from_bytes(b[0:32], "big")
    n = int.from_bytes(b[arr_off : arr_off + 32], "big")
    base = arr_off + 32
    outs = []
    for i in range(n):
        rel = int.from_bytes(b[base + i * 32 : base + (i + 1) * 32], "big")
        tstart = base + rel
        ok = int.from_bytes(b[tstart : tstart + 32], "big") == 1
        doff = int.from_bytes(b[tstart + 32 : tstart + 64], "big")
        dlen = int.from_bytes(b[tstart + doff : tstart + doff + 32], "big")
        data = b[tstart + doff + 32 : tstart + doff + 32 + dlen]
        assert ok, f"Multicall3 subcall {i} failed"
        outs.append("0x" + data.hex())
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
                req = urllib.request.Request(
                    url, data=body,
                    headers={"Content-Type": "application/json", "User-Agent": "curl/8.5.0"},
                )
                with urllib.request.urlopen(req, timeout=8) as r:
                    d = json.loads(r.read().decode())
                res = d.get("result")
                if res is not None and (not isinstance(res, str) or res.startswith("0x")):
                    return res
            except Exception:
                continue
        time.sleep(0.4 * (attempt + 1))
    raise RuntimeError(f"RPC {method} failed across {RPCS}")


def s256(h):
    v = int(h, 16)
    return v - (1 << 256) if v >= (1 << 255) else v


def parse_slot0(hexstr):
    d = hexstr[2:]
    return int(d[0:64], 16), s256(d[64:128])


def main():
    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    report = json.load(open(os.path.join(repo_root, "results", "canary_v31_final_report.json")))
    fills = report["external_fills"]

    records = []
    for idx, f in enumerate(fills, 1):
        blk = f["blk"]
        pre_tag = hex(blk - 1)
        mc_hex = rpc_one("eth_call", [{"to": MULTICALL3, "data": MC_DATA}, pre_tag], start_idx=idx)
        res = decode_aggregate3(mc_hex)
        rcpt = rpc_one("eth_getTransactionReceipt", [f["tx"]], start_idx=idx + 1)

        m_sp, m_tick = parse_slot0(res[0])
        m_liq = int(res[1], 16)
        v31_sp, v31_tick = parse_slot0(res[2])
        v31_liq = int(res[3], 16)
        v35_sp, v35_tick = parse_slot0(res[4])
        v35_liq = int(res[5], 16)
        cv4_sp, cv4_tick = parse_slot0(res[6])
        cv4_liq = int(res[7], 16)

        eff_gas_wei = int(rcpt.get("effectiveGasPrice", "0x0"), 16)
        tx_gas_used = int(rcpt.get("gasUsed", "0x0"), 16)

        max_usdc_xfer = 0.0
        for lg in rcpt.get("logs", []):
            if lg.get("address", "").lower() == USDC and lg.get("topics") and lg["topics"][0].lower() == TRANSFER_TOPIC:
                amt = int(lg["data"], 16) / 1e6
                if amt > max_usdc_xfer:
                    max_usdc_xfer = amt

        Q96 = 2 ** 96
        m_px = (m_sp / Q96) ** 2 * 1e12
        v31_px = 1e12 / ((v31_sp / Q96) ** 2)
        v35_px = 1e12 / ((v35_sp / Q96) ** 2)
        cv4_px = (cv4_sp / Q96) ** 2 * 1e12

        rec = {
            "fill_index": idx,
            "blk": blk,
            "pre_blk": blk - 1,
            "tx": f["tx"],
            "side": f["side"],
            "router": f["router"],
            "router_label": f["router_label"],
            "mizan_vol_usd": f["vol_usd"],
            "parent_usdc_max_transfer": round(max_usdc_xfer, 6),
            "eff_gas_price_gwei": round(eff_gas_wei / 1e9, 4),
            "eff_gas_price_wei": eff_gas_wei,
            "tx_gas_used": tx_gas_used,
            "mizan_pre": {"sqrtPriceX96": str(m_sp), "tick": m_tick, "liquidity": str(m_liq), "px_usd": round(m_px, 4)},
            "v3_1bp_pre": {"sqrtPriceX96": str(v31_sp), "tick": v31_tick, "liquidity": str(v31_liq), "px_usd": round(v31_px, 4)},
            "v3_5bp_pre": {"sqrtPriceX96": str(v35_sp), "tick": v35_tick, "liquidity": str(v35_liq), "px_usd": round(v35_px, 4)},
            "canon_v4_5bp_pre": {"sqrtPriceX96": str(cv4_sp), "tick": cv4_tick, "liquidity": str(cv4_liq), "px_usd": round(cv4_px, 4)},
            "observed_fee_bps": f["fee_bps"],
            "observed_markout_60s_usd": f["markout_60s_usd"],
            "observed_markout_60s_bps": f["markout_60s_bps"],
            "p60_v3_1bp": f["p60_v3_1bp"],
            "pool_dETH": f["pool_dETH"],
            "pool_dUSDC": f["pool_dUSDC"],
        }
        records.append(rec)
        print(f"#{idx:2d} blk={blk} {f['side']:8s} vol=${f['vol_usd']:6.2f} parent=${max_usdc_xfer:8.2f} gas={eff_gas_wei/1e9:5.2f}gwei | mizan=${m_px:.2f} v3_1bp=${v31_px:.2f} v3_5bp=${v35_px:.2f} cv4=${cv4_px:.2f}", flush=True)

    out_path = os.path.join(repo_root, "results", "canary_42_pretrade_competing_quotes.json")
    with open(out_path, "w") as fp:
        json.dump({"network": "Ethereum Mainnet", "fills": records}, fp, indent=2)
    print(f"\nSAVED {len(records)}/42 PRE-TRADE COMPETING QUOTE SNAPSHOTS -> {out_path}", flush=True)


if __name__ == "__main__":
    main()
