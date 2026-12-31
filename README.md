# Project MIZAN (`mizan-quant`)

**Router-Native, Sovereign, Zero-LVR Uniswap v4 PropAMM, Base Mainnet (`chainId = 8453`) Singularity Stack (Engines #1–#4), Split-Book Dual-Wall CLOB, Zero-Admin Immutable ERC-4626 Alpha Vault, and `$0`-Capital `PoolManager.unlock()` Cyclic Arbitrage — 100% Strictly Halal Pure-Spot.**

> **Full Live Ethereum Mainnet Performance & 42-Fill Forensic Ledger:** [`PERFORMANCE.md`](PERFORMANCE.md)  
> **Machine-Readable Mainnet Telemetry Dataset:** [`results/canary_v31_final_report.json`](results/canary_v31_final_report.json)  
> **Live Base Mainnet `200ms` Shadow Capture (`300` blocks / `24,000` cycles):** [`results/base_arb_shadow_capture.json`](results/base_arb_shadow_capture.json)

---

## Base Mainnet (`chainId = 8453`) Singularity Stack (Engines #1–#4, Gate 1 + Gate 2 Verified)

Built and fork-verified on live Base Mainnet (`200ms` Denim, `0.005 gwei` base fee, `0%` PBS bribe, `0%` MIZAN fee vs `16.67%–25%` rival Uniswap protocol fee):

| Engine / Module | Contracts / Crate | Verified Size / LOC / Gate |
| :--- | :--- | :--- |
| **Engines #1 + #2 (Hook & Clone Factory)** | [`MizanOmnibusV3Hook.sol`](contracts/MizanOmnibusV3Hook.sol), [`MizanCloneFactory.sol`](contracts/MizanCloneFactory.sol) | `22,443 B` runtime (`<= 24,576 B`), **`0`** `GASPRICE`/`BASEFEE`/`ORIGIN`/`COINBASE` opcodes, **`0`** `BeforeSwapDelta`, `$0/day`-keeper self-teleporting `slot0`, `Spot ⋈ 36s-TWAP`, DST-safe UTC Weekend Air-Gap (`EURC/USDC`, `PAXG/USDC`), Base meadows (`TAO`/`AERO`/`UNI`/capped `noice`; hard-excluding `VVV`/`AAVE`/`MORPHO`/`cbETH`/`wstETH`), EIP-1167 clones + `10%` `Ujrah` splitter (`4,887 B` / `1,165 B`) |
| **Engine #3 (`$0`-Cap Cyclic Arb & Firepit)** | [`MizanZeroCapUnlockExecutor.sol`](contracts/MizanZeroCapUnlockExecutor.sol), [`rust_engine2/crates/mizan-base-arb`](rust_engine2/crates/mizan-base-arb) | `14,324 B` runtime; `0%`-fee `PoolManager.unlock()` atomic cycles + Halal-whitelisted Base Firepit Knapsack (`uniSpent` guard, `NonHalalTokenForbidden`); Rust `ws_newHeads+multicall3` engine (`7/7` tests + `300`-block live Base shadow run: `24,000` cycles in `59.33s`, `12–38 ms` solve, `tx_broadcast_count = 0`) |
| **Engine #4 Core (Immutable Vault)** | [`MizanAlphaVaultV2.sol`](contracts/MizanAlphaVaultV2.sol), [`ERC4626.sol`](contracts/libs/ERC4626.sol), [`MizanAlphaMath.sol`](contracts/libs/MizanAlphaMath.sol) | **`250` non-empty LOC (`< 300`)**, `15,407 B` runtime, **`0`** admin/owner/upgrade ABI selectors (`46` functions), path-independent `isqrt((P_t * 1e36) / P_0)` `+0.000000%` HODL ratchet, `inventorySkewBps <= 1500` |
| **Unified Base Deploy & Verification Gate** | [`DeployBaseSingularityStack.s.sol`](contracts/script/DeployBaseSingularityStack.s.sol), [`verify_base_stack.sh`](scripts/verify_base_stack.sh), [`check_bytecode_and_loc.py`](scripts/check_bytecode_and_loc.py) | `39/39` baseline + challenger tests, `27/27` live Base fork/fuzz/invariant suites (`10,000` fuzz runs, `4/4` invariants / `1,536` calls / `0` reverts, `IStateView.getLiquidity > 1e18`), `8/8` Rust release tests; Base fork deploy dry-run **`22.52M` gas (`0.000248 ETH`)** for all 4 engines + 4 flagship vaults |

---

## Live Ethereum Mainnet Canary Highlights (`3.857` Days, Graduated & 100% Withdrawn)

Self-funded with `$510` on native `ETH(0)/USDC` (`tickSpacing = 10`) competing head-to-head against Ethereum Mainnet's `1 bp` Uniswap v3 and `5 bp` native Uniswap v4 pools—with **zero allowlist PRs, zero grants, zero whitelisting, and zero leverage**:

| Live Mainnet Metric | Verified On-Chain Result (`#26604227` – `#26631936`) |
| :--- | :--- |
| **Permissionless Solver Discovery** | **`22m 24s` (`+111 blocks`)** after stripping `GASPRICE`/`BASEFEE` opcodes (`0` fills in 13h before -> `42` fills after) |
| **External Organic Volume & Fills** | **`$3,177.69`** across **`42` fills**, **`8` routers**, **`33` EOAs** (**`6.23x`** TVL turnover / **`1.62x/day`** / **`589.6x/yr`** annualized) |
| **Primary Organic Aggregator** | **`0x Protocol MainnetSettler`** (`0xd2666ef1...46f4`): **`28` fills**, **`$1,982.19` (`62.38%` share)**, `+3.39 bps` 60s markout |
| **Volume-Weighted Realized Fee** | **`16.78 bps`** (`$5.3323` gross fees; **`98.9%`** annualized gross fee APR on `$510` TVL) |
| **60s Realized Markout (Zero-LVR Proof)** | **`+$0.8998` (`+2.83 bps`)** across all 42 fills (`25/42` green); **`+3.40 bps`** across post-tuning 40 fills |
| **Crash Defense vs 50/50 HODL** | Returned **`$501.03`** vs **`$500.00`** 50/50 HODL (**`+$1.04` / `+0.21%` alpha** pre-fixed-gas across a `-3.92%` ETH selloff) |
| **Autonomous Zero-Cost `slot0` Teleports** | **`88 / 88` live Mainnet teleports** (`0` wei slippage, `0` reverts) |
| **Flashbots Protect Keeper Reliability** | **`604` live private txs / `0` reverts (`100.00%` inclusion & execution)** |
| **Graduation Withdrawal** | **`$524.60`** total returned to cold wallet (`+$503.87 USDC` + `+0.014942 ETH`, `$0.27` gas, **`0` wei residue**) |

---

## Verified Deployed Ethereum Mainnet Contracts

| Contract | Mainnet Address | Verification | Role |
| :--- | :--- | :--- | :--- |
| **`MizanDynamicFeeHook` v3.1** | [`0x0a2378aEfA91bd55aA1135A255839F173b47e8C0`](https://etherscan.io/address/0x0a2378aEfA91bd55aA1135A255839F173b47e8C0) | Etherscan + Sourcify Verified | Pure `DYNAMIC_FEE_FLAG` 8-layer LVR shield (`0` `BeforeSwapDelta`, `0` `GASPRICE`/`BASEFEE`) |
| **`MizanSplitBookManager`** | [`0x281caCf3b1c976884E23298bf108187d07680e8b`](https://etherscan.io/address/0x281caCf3b1c976884E23298bf108187d07680e8b) | Etherscan + Sourcify Verified | Dual-Wall Split-Book CLOB + `0`-wei `slot0` teleport + `ZeroLivenessGapForbidden()` |
| **`MizanPhantomOmnibusHook` v2** | [`0x4f39b35D79E53BD45F83F6C4Bc40846Cc3eC28c0`](https://etherscan.io/address/0x4f39b35D79E53BD45F83F6C4Bc40846Cc3eC28c0) | Etherscan + Sourcify Verified | 5-pool shared ERC-6909 JIT multiplexer + 4-layer on-chain V3 anchor anti-drag guard |
| **`MizanHookFactory`** | [`0x7704390150192ABD40f404Da203C3Cb89D8480E6`](https://etherscan.io/address/0x7704390150192ABD40f404Da203C3Cb89D8480E6) | Etherscan + Sourcify Verified | 1-tx DAO/LP launcher for non-custodial `MizanSplitBookVault` ERC-4626 pools |
| **Multi-Tenant Hook** | [`0xe80812D931526F9d85682A34673c190797bD68c0`](https://etherscan.io/address/0xe80812D931526F9d85682A34673c190797bD68c0) | Etherscan + Sourcify Verified | Per-pool isolated keeper/owner multi-tenant hook backing `MizanHookFactory` |

---

## Core Architecture

1. **8-Layer Single-Slot Dynamic LVR Shield (`contracts/MizanDynamicFeeHook.sol`)**
   - In-block **3-pool atomic anchor median guard** (`v3 1bp`, `v3 5bp`, `v4 extsload` `8k`-gas-capped staticcalls) neutralizing `idx 0` CEX-DEX latency snipers.
   - Realized volatility EWMA, 5x5 zero-sqrt Cholesky covariance, size-convex quadratic fee curve, directional Hawkes flow toxicity, and soft 5% SLAC cross-tx barrier (never reverting aggregator quote ladders).
   - Strictly `0` `GASPRICE` / `BASEFEE` / `ORIGIN` / `COINBASE` / `BeforeSwapDelta` -> **provable `0`-wei `eth_call == live_tx` quote parity** for `V4Quoter`, `UniversalRouter`, `0x`, and Tycho DCI.
2. **Split-Book Dual-Wall CLOB & Sovereign `L == 0` `slot0` Teleportation (`contracts/MizanSplitBookManager.sol`)**
   - Eliminates concentrated-liquidity capital waste (`L = min(L_0, L_1)`) using independent non-overlapping Bid (`USDC`) and Ask (`ETH`) walls projecting **`$708k–$1.03M` virtual depth from `$510`**.
   - Single sovereign LP ownership (`beforeAddLiquidity` gated) kills 100% of JIT LP sniping and allows burning positions to transient `L == 0`, teleporting `slot0` onto live fair price (guarded within `±50 bps` of the 3-pool anchor) for **`0 wei` slippage**, and re-minting in one atomic `unlock()` callback.
   - Enforces `ZeroLivenessGapForbidden()` (`L >= 1,000` microscopic dust floor during Volatility Air-Gap) so `StateView.getLiquidity(poolId)` never drops to `0`.
3. **Non-Custodial ERC-4626 Pooled Vault (`contracts/MizanSplitBookVault.sol`) & SaaS Factory (`contracts/MizanHookFactory.sol`)**
   - Scales sovereign `L == 0` teleportation to multi-LP institutional TVL while staying **`0.00%` exempt from Uniswap v4's `10%–25%` protocol fee tax**.
   - Fork-proven at **`$5.10M` TVL** (`$8.67B` active depth, beating `CanonV4 5bp` by **`+188.7 bps`** on a `$50k` swap, defeating `$100k` donation inflation and same-block vault-share JIT).
4. **V3-Anchored ERC-6909 Phantom Omnibus (`contracts/MizanPhantomOmnibusHook.sol`)**
   - Multiplexes one shared ERC-6909 treasury across multiple `30 bp` pure-spot pools (`ETH/PAXG`, `ETH/LINK`, `ETH/UNI`, `ETH/WBTC`, `ETH/USDC`) with 4-layer pre/post-swap V3-anchor anti-drag protection.
5. **MIZAN v4 Research — Router-Aware Discrete Inverse Routing (`contracts/libs/MizanInverseRoutingMath.sol`)**
   - Additive-above-LVR-floor piecewise exact-input fee (`< 200 gas`, stateless `sEq` repair budget with `0` extra `SSTORE`s), dedicated exact-input endogenous fee boundary (`computeExactInEndogenousBounds`), and discrete multi-grid minimax optimizer (`computeDiscreteGridMinOvershootFee` across `{10%, 5%, 2%}` sampling ladders).
   - Verified in [`contracts/test/MizanV4InverseRouting.t.sol`](contracts/test/MizanV4InverseRouting.t.sol) (`7/7 PASS`, including the State #4 `$165` `4541 vs 4547` exact-input regression and Fill #4/#13 non-monotonic discrete-grid tests) and replayed against both the 42 won fills (same-block `#30->#31` chained) and 40 real unwon Mainnet swaps ([`results/unwon_mainnet_opportunity_set.json`](results/unwon_mainnet_opportunity_set.json), full per-order ledger in [`results/v4_inverse_shadow_replay.json`](results/v4_inverse_shadow_replay.json)).
6. **Rust Production Keeper & `HookModeBnBSolver` (`rust_engine2/`)**
   - `mizan-eth-keeper`: Multi-exchange spot + Stoikov microprice/OBI + BTC->ETH lead-lag oracle & Flashbots Protect Split-Book teleportation engine (`604/604` live txs, `0` reverts).
   - `mizan-engine2-bnb`: Zero-allocation stack-only global non-convex arbitrage solver (`p50 = 3.74 us`, `p95 = 6.38 us` across 800 shocks, `max_diff = $2.72e-8`).

---

## Repository Layout

- `PERFORMANCE.md` — Complete 3.857-day Ethereum Mainnet performance report, 42-fill ledger, router attribution, scaling economics, and 6-tx graduation audit.
- `contracts/` — Production Solidity 0.8.26 (Cancun) contracts, Q32/fixed-point math libs (`libs/`), Foundry unit + live-fork test suites (`test/`), and deployment/upgrade scripts (`script/`).
- `rust_engine2/` — Rust Ethereum Flashbots keeper (`src/bin/mizan_eth_keeper.rs`), bare-metal `revm` shadow runner (`src/bin/mizan_live_shadow.rs`), and zero-allocation `HookModeBnBSolver` crate (`src/lib.rs`, `tests/parity_800.rs`).
- `scripts/` — Read-only Ethereum Mainnet & multi-chain truth scanners, canary scorecard (`canary_scorecard.py`), and Stoikov OBI backtesters.
- `results/` — Frozen live Mainnet canary telemetry (`canary_v31_final_report.json`) and live RPC empirical truth reports.
- `docs/` — [`UNISWAP_FOUNDATION_GRANT_PITCH.md`](docs/UNISWAP_FOUNDATION_GRANT_PITCH.md) and [`ROUTING_API_ALLOWLIST_PR.md`](docs/ROUTING_API_ALLOWLIST_PR.md).

---

## Quickstart Verification

```bash
# 1. Run full Base Mainnet (8453) build, fork/fuzz/invariant, opcode/LOC, Rust & shadow gate
BASE_RPC_URL=https://mainnet.base.org bash scripts/verify_base_stack.sh

# 2. Dry-run Base Mainnet unified deployment script on live Base fork (ZERO broadcasts, ZERO secrets)
forge script contracts/script/DeployBaseSingularityStack.s.sol:DeployBaseSingularityStack --fork-url https://mainnet.base.org -vv

# 3. Run Foundry local unit, fuzz & challenger tests (Solc 0.8.26, Cancun EVM — 39/39 PASS)
forge test --match-contract "MizanDynamicFeeHookTest|MizanV2HookTest|MizanV4InverseRoutingTest|MizanChallengerProbesTest" -vv

# 4. Run Rust workspace tests + live Base shadow run (ZERO broadcasts)
cd rust_engine2
cargo test --workspace --release -- --nocapture
cargo run --release -p mizan-base-arb -- --shadow --max-ticks 60 --timeout-sec 30
```
