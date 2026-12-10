# Project MIZAN (`mizan-quant`)

Pure-spot multi-asset DeFi market making (**Engine 1**, Uniswap v4 custom-accounting hook) and exact global non-convex arbitrage routing (**Engine 2**, 0%-fee Uniswap v4 flash-accounting Hook-Mode Branch-and-Bound solver) engineered for HyperEVM, Elysium, and Unichain.

## Key Verified Results

| Benchmark / Verification Layer | Result | Scope & Artifacts |
| --- | --- | --- |
| **Locked Dev Split** (seeds 101–104 + 400 shocks) | **MIZAN v0 `-78,492.7` → v2 `+8,760.3` / v2.1 `+8,466.0`** | Pure-spot ($q_k \ge 0$), `$0.00` exploit leak, `100.00%` E2 capture (`sim/`, `strategies/`) |
| **Locked Unseen Holdout** (seeds 201–204 + 400 unseen shocks) | **MIZAN v0 `-73,337.9` → v2 `+9,299.6` / v2.1 `+9,153.3`** | `E1 = +$1,803.8/d` (`+5.57 bps` 5s markout, `2.76%` worst DD), `E2 = +$134.14/d` (`99.98%` capture) |
| **Mainnet Security Audit** (200 burst blocks) | **Thin-book spoof `$336 → $0.00`; intra-block poison `920.2 → 0.00 bps`** | Directed Tier-1 anchor-masked Kalman + once-per-block Slot-1 lock (`tests/mainnet_security_audit.py`) |
| **Sudden-Onset Calm-Start -35% Crash** (unseen holdout) | **`12.63%` DD vs `28.49%` HODL (`+$955.41` 6h pure-spot alpha)** | Correlated multi-asset drawdown detector (`mizan_coordinator.ipynb`) |
| **Solc 0.8.26 / Foundry 1.10.1 Cancun EVM** (`isolate = true`) | **10 / 10 tests pass** (8 local + 2 live mainnet forks, 20,000 EVM fuzz runs) | Unichain Tx #2 **`26,327 gas`**, HyperEVM Tx #2 **`28,963 gas`**, Hop #2 **`12,445 gas`**, Slot-0 Q32 Yul **`4,250 gas`** (`contracts/`) |
| **Live Pinned-Block Mainnet Forks** (`MizanLiveFork.t.sol`) | **Unichain block `66182627` + HyperEVM 30M big block `53552141` PASS** | CREATE2 `0x...0088` deploy + real 24,050-byte `PoolManager.initialize` & `$50 USDC → WETH` swap (**`47,279`** total gas) |
| **Rust 1.100.1 Engine 2** (`cargo test --release`, 800 shocks) | **`p50 = 3.74 µs`, `p95 = 6.38 µs`, `max = 74.33 µs`, `max_diff = $2.72e-8`** | Zero-allocation stack-only crate (`rust_engine2/`); `-O3` C11 mirror: `4.76 µs` p95, `$0.00e+00` diff |

Full technical analysis and deployment plan: [`project-mizan-v2-research-report.md`](project-mizan-v2-research-report.md).

## Repository Layout

- `contracts/` — Production Uniswap v4 custom-accounting hook (`MizanV2Hook.sol`), division-free Q32 Yul math library (`libs/MizanSlotMath.sol`), local + live pinned-block mainnet fork Foundry tests (`test/MizanV2Hook.t.sol`, `test/MizanLiveFork.t.sol`), and CREATE2 `HookMiner` salt miner (`script/MineAndDeployMizan.s.sol`).
- `rust_engine2/` — Zero-allocation stack-only Rust `HookModeBnBSolver` crate (`src/lib.rs`, `src/shadow_runner.rs`), 800-shock integration test (`tests/parity_800.rs`, `tests/shocks_800_fixture.tsv`), native C11 mirror (`hook_mode_bnb.c`), and deployment playbook (`README.md`).
- `sim/` — Locked deterministic multi-regime market & non-convex Engine 2 arbitrage benchmark (`market_env.py`, `engine2_env.py`, `evaluate.py`, `evm_slots.py`).
- `strategies/` — Full hillclimbing progression from `baseline_mizan_v0.py` through Layer 1 experiments, `exp_l2_mizan_v1_fusion.py`, `exp_l3_mizan_v2_champion.py`, and mainnet-hardened `mizan_v2_1_mainnet.py`.
- `tests/` — Adversarial thin-book spoofing audit (`mainnet_security_audit.py`), 80,000-case 256-bit fixed-point & cross-decimal verifier (`verify_evm_fixed_point.py`), native Engine 2 benchmark (`bench_native_engine2.py`), and no-broadcast read-only live RPC shadow probe (`live_shadow_unichain_base.py`).
- `analysis/`, `scripts/`, `figures/`, `results/` — Diagnostics, plotting helpers, captured SVG/PNG figures, and read-only live RPC telemetry (`results/live_shadow_report.json`).
- `sources/mizan_idea.txt` — Original Project MIZAN architecture specification.
- `mizan_coordinator.ipynb` — End-to-end experiment coordinator notebook.
- `project-mizan-v2-research-report.md` — Standalone research paper & grant/incubator specification (with assets in `project-mizan-v2-research-report.assets/`).

## Quickstart Verification

```bash
# 1. Run Python locked benchmark + security & 80k fixed-point audits
python -m tests.mainnet_security_audit
python -m tests.verify_evm_fixed_point

# 2. Run real Rust release 800-shock parity & latency suite
cd rust_engine2 && cargo test --release -- --nocapture && cd ..

# 3. Run real Foundry Cancun local (8/8) + live Unichain/HyperEVM mainnet fork (2/2) tests
forge test -vv
```
