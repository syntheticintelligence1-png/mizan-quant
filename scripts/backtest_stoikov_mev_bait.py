#!/usr/bin/env python3
"""
BREAKTHROUGH #2 — ADVERSARIAL STOIKOV MEV-BOT BAITING BACKTEST ON REAL LIVE 24H MAINNET LOGS!
Parses every live tick from `.bg-logs/mizan_eth_keeper_live.log` (real Coinbase+Kraken+Gemini+Bitstamp
ticks with real L1 OBI & BTC->ETH lead-lag!) and tests the exact Adversarial Baiting Hypothesis:
  - When ETH spikes UP (+jump >= thresh) while Stoikov OBI strongly opposes (obi <= -obi_min)
    -> Bait MEV bots into BUYING our ETH (giving them a 1.0 bp "arb" at P_spike - 1.0 bp!)
    -> Measure REALIZED 15s / 30s / 60s markout when ETH reverts!
  - Symmetrically when ETH dumps DOWN (-jump <= -thresh) while OBI >= +obi_min
    -> Bait MEV bots into SELLING ETH to us at P_dump + 1.0 bp!
"""
import os, re, statistics

LOG_PATH = os.environ.get("KEEPER_LOG_PATH", ".bg-logs/mizan_eth_keeper_live.log")
pat = re.compile(
    r"\[tick\s+(\d+)\s+\|\s+blk #(\d+)\]\s+ETH=\$([\d.]+)\s+\(pred=\$([\d.]+)\s+obi=([+-][\d.]+)\s+\d+src\)\s+BTC=\$(\d+).*?jumps=\(([+-]\d+),([+-]\d+)\)tbp"
)

ticks = []
with open(LOG_PATH, "r", errors="ignore") as f:
    for line in f:
        m = pat.search(line)
        if m:
            ticks.append({
                "tick": int(m.group(1)),
                "blk": int(m.group(2)),
                "eth": float(m.group(3)),
                "pred": float(m.group(4)),
                "obi": float(m.group(5)),
                "btc": float(m.group(6)),
                "j_eth_bp": int(m.group(7)) / 10.0,
                "j_btc_bp": int(m.group(8)) / 10.0,
            })

print(f"=== STOIKOV ADVERSARIAL MEV-BOT BAITING BACKTEST ({len(ticks):,} REAL LIVE TICKS) ===")
if len(ticks) < 20:
    print("Not enough ticks with OBI yet.")
    raise SystemExit(0)

# Only evaluate contiguous segments (blk diff <= 3 between ticks, ~5s/tick -> 3 ticks = 15s, 6 ticks = 30s, 12 ticks = 60s)
for jump_thresh, obi_thresh, bait_disc_bp in [
    (1.5, 0.50, 1.0),
    (2.5, 0.50, 1.0),
    (2.5, 0.65, 1.0),
    (3.5, 0.60, 1.5),
    (0.0, 0.70, 0.5), # Pure extreme OBI divergence bait (even without spike!)
]:
    m15, m30, m60 = [], [], []
    wins30 = 0
    for i in range(len(ticks) - 12):
        t = ticks[i]
        t15 = ticks[i + 3]
        t30 = ticks[i + 6]
        t60 = ticks[i + 12]
        if (t60["blk"] - t["blk"]) > 10 or (t60["blk"] < t["blk"]):
            continue
        # Direction = +1 means we bait bots to BUY ETH from us (we SELL at eth - bait_disc_bp; profit if future eth < fill!)
        # Direction = -1 means we bait bots to SELL ETH to us (we BUY at eth + bait_disc_bp; profit if future eth > fill!)
        sig = 0
        if t["j_eth_bp"] >= jump_thresh and t["obi"] <= -obi_thresh and t["pred"] < t["eth"]:
            sig = +1 # Fake UP spike opposed by heavy ask OBI -> sell into MEV bots!
        elif t["j_eth_bp"] <= -jump_thresh and t["obi"] >= obi_thresh and t["pred"] > t["eth"]:
            sig = -1 # Fake DOWN dump opposed by heavy bid OBI -> buy from MEV bots!
        if sig == 0:
            continue

        # Realized markout in bps (net of giving MEV bots `bait_disc_bp` rebate to guarantee they hit us!)
        r15 = sig * ((t["eth"] - t15["eth"]) / t["eth"] * 1e4) - bait_disc_bp
        r30 = sig * ((t["eth"] - t30["eth"]) / t["eth"] * 1e4) - bait_disc_bp
        r60 = sig * ((t["eth"] - t60["eth"]) / t["eth"] * 1e4) - bait_disc_bp
        m15.append(r15); m30.append(r30); m60.append(r60)
        if r30 > 0:
            wins30 += 1

    if m30:
        avg15 = statistics.mean(m15)
        avg30 = statistics.mean(m30)
        avg60 = statistics.mean(m60)
        med30 = statistics.median(m30)
        wr = (wins30 / len(m30)) * 100.0
        print(f"  |j|>={jump_thresh:3.1f}bp & |OBI|>={obi_thresh:.2f} (bait -{bait_disc_bp:.1f}bp): N={len(m30):4d} | Win30s={wr:5.1f}% | avg15s={avg15:+5.2f}bp | avg30s={avg30:+5.2f}bp (med={med30:+5.2f}bp) | avg60s={avg60:+5.2f}bp")
    else:
        print(f"  |j|>={jump_thresh:3.1f}bp & |OBI|>={obi_thresh:.2f}: N=0")
