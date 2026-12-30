#!/usr/bin/env python3
"""
TEST BOTH HYPOTHESES ON 9,296 REAL LIVE TICKS:
  A) Mean-Reversion Fade (just proved NEGATIVE: -4.53bp at 60s on |j|>=3.5bp!)
  B) BTC->ETH Lead-Lag + OBI Continuation Baiting (when BTC leads ETH OR OBI confirms momentum,
     bait lagging on-chain MEV bots into selling ETH to us BEFORE ETH continues!)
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
                "blk": int(m.group(2)), "eth": float(m.group(3)), "pred": float(m.group(4)),
                "obi": float(m.group(5)), "j_eth": int(m.group(7))/10.0, "j_btc": int(m.group(8))/10.0
            })

print(f"=== MOMENTUM / BTC-LEAD-LAG / OBI-CONFIRMATION BAITING BACKTEST ({len(ticks):,} REAL LIVE TICKS) ===")
configs = [
    ("BTC-Lead Gap >= 2.0bp (1.1*btc - eth)", lambda t: 1 if (1.1*t["j_btc"] - t["j_eth"]) >= 2.0 else (-1 if (1.1*t["j_btc"] - t["j_eth"]) <= -2.0 else 0)),
    ("BTC-Lead Gap >= 3.5bp",                 lambda t: 1 if (1.1*t["j_btc"] - t["j_eth"]) >= 3.5 else (-1 if (1.1*t["j_btc"] - t["j_eth"]) <= -3.5 else 0)),
    ("BTC-Lead >= 2.0bp + OBI confirms >=0.4",lambda t: 1 if (1.1*t["j_btc"] - t["j_eth"]) >= 2.0 and t["obi"] >= 0.4 else (-1 if (1.1*t["j_btc"] - t["j_eth"]) <= -2.0 and t["obi"] <= -0.4 else 0)),
    ("Joint ETH+BTC Breakout >= 3.0bp + OBI", lambda t: 1 if t["j_eth"] >= 3.0 and t["j_btc"] >= 3.0 and t["obi"] >= 0.3 else (-1 if t["j_eth"] <= -3.0 and t["j_btc"] <= -3.0 and t["obi"] <= -0.3 else 0)),
    ("Pure OBI Continuation |OBI| >= 0.75",   lambda t: 1 if t["obi"] >= 0.75 else (-1 if t["obi"] <= -0.75 else 0)),
    ("Pure Pred-Mid Shift >= 1.5bp",          lambda t: 1 if ((t["pred"]-t["eth"])/t["eth"]*1e4) >= 1.5 else (-1 if ((t["pred"]-t["eth"])/t["eth"]*1e4) <= -1.5 else 0)),
    ("Pure Pred-Mid Shift >= 2.5bp",          lambda t: 1 if ((t["pred"]-t["eth"])/t["eth"]*1e4) >= 2.5 else (-1 if ((t["pred"]-t["eth"])/t["eth"]*1e4) <= -2.5 else 0)),
]

for name, fn in configs:
    # dir = +1 means price predicted to GO UP -> we BUY ETH from MEV bots at eth (baiting them at -0.5bp rebate) -> profit if future > now!
    g15, g30, g60 = [], [], []
    w30 = 0
    for i in range(len(ticks) - 12):
        t, t15, t30, t60 = ticks[i], ticks[i+3], ticks[i+6], ticks[i+12]
        if (t60["blk"] - t["blk"]) > 10 or (t60["blk"] < t["blk"]):
            continue
        d = fn(t)
        if d == 0: continue
        r15 = d * ((t15["eth"] - t["eth"]) / t["eth"] * 1e4)
        r30 = d * ((t30["eth"] - t["eth"]) / t["eth"] * 1e4)
        r60 = d * ((t60["eth"] - t["eth"]) / t["eth"] * 1e4)
        g15.append(r15); g30.append(r30); g60.append(r60)
        if r30 > 0: w30 += 1
    if g30:
        print(f"  {name:38s} | N={len(g30):4d} | Win30s={w30/len(g30)*100:5.1f}% | gross15s={statistics.mean(g15):+5.2f}bp | gross30s={statistics.mean(g30):+5.2f}bp | gross60s={statistics.mean(g60):+5.2f}bp")
    else:
        print(f"  {name:38s} | N=0")
