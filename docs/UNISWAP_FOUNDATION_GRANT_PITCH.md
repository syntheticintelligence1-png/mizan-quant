# Project MIZAN v3.1 — Uniswap Foundation Hook Grant & Audit-Subsidy Proposal

## Executive Summary
**Project MIZAN** introduces a **100% Router-Native, Sovereign, Zero-LVR Uniswap v4 PropAMM & Non-Custodial ERC-4626 Pooled Vault** that eliminates Loss-Versus-Rebalancing (LVR), Just-In-Time (JIT) LP fee-sniping, and concentrated-liquidity capital waste—**without using `BeforeSwapDelta`**, preserving 100% native compatibility with `V4Quoter`, `UniversalRouter`, Tycho DCI, and permissionless Ethereum solvers.

Unlike theoretical proposals, **MIZAN v3.1 has already completed a self-funded, 3.857-day live Ethereum Mainnet canary** (`#26604227`–`#26631936`), Etherscan + Sourcify verified, organically indexed by **`0x Protocol MainnetSettler`** (`28` fills, `62.38%` of volume) and `7` additional permissionless routers across **`42` external fills (`$3,177.69` vol / `6.23x` TVL turnover, `16.78 bps` avg fee, `+2.83 bps` strictly positive 60s realized markout — ZERO LVR, `88/88` autonomous zero-cost `slot0` teleports, `604/604` Flashbots keeper txs with `0` reverts)**, and cleanly graduated with 100% of capital returned (`0` wei residue). Full telemetry: [`../PERFORMANCE.md`](../PERFORMANCE.md).

We are applying for a **Uniswap Foundation Hook Grant + Audit Subsidy (Areta / Spearbit / Trail of Bits)** to:
1. Formally audit **`MizanDynamicFeeHook` v3.1** + **`MizanSplitBookVault` (ERC-4626)** for public non-custodial multi-LP launch.
2. Open-source the **Sovereign Split-Book Dual-Wall CLOB + Zero-Cost `slot0` Teleportation SDK** for the broader Uniswap v4 builder ecosystem.
3. Expand deployments to high-velocity Uniswap v4 L2 ecosystems (e.g., Robinhood Chain `4663`, Base, Unichain).

---

## Live Verified Ethereum Mainnet Evidence (Self-Funded Canary)

| Artifact / On-Chain Proof | Live Mainnet Address / Verified Receipt |
|---|---|
| **`MizanDynamicFeeHook` v3.1 (`0x...28C0`)** | [`0x0a2378aEfA91bd55aA1135A255839F173b47e8C0`](https://etherscan.io/address/0x0a2378aEfA91bd55aA1135A255839F173b47e8C0) — **Etherscan `Pass - Verified` + Sourcify Verified** (`22,120 B`, `< 24,576 B` EIP-170) |
| **`MizanSplitBookManager` (Dual-Wall CLOB)** | [`0x281caCf3b1c976884E23298bf108187d07680e8b`](https://etherscan.io/address/0x281caCf3b1c976884E23298bf108187d07680e8b) — **Etherscan `Pass - Verified` + Sourcify Verified** (`8,728 B`) |
| **`MizanPhantomOmnibusHook` v2 (V3-Anchored ERC-6909 JIT Multiplexer)** | [`0x4f39b35D79E53BD45F83F6C4Bc40846Cc3eC28c0`](https://etherscan.io/address/0x4f39b35D79E53BD45F83F6C4Bc40846Cc3eC28c0) — **5-pool shared ERC-6909 multiplexer** (`ETH/PAXG`, `ETH/LINK`, `ETH/UNI`, `ETH/WBTC`, `ETH/USDC`), 4-layer anti-drag V3 anchor defense (`14,687 B`, `0` `GASPRICE`/`BASEFEE`) |
| **`MizanHookFactory` (Permissionless SaaS Rail)** | [`0x7704390150192ABD40f404Da203C3Cb89D8480E6`](https://etherscan.io/address/0x7704390150192ABD40f404Da203C3Cb89D8480E6) + Multi-Tenant Hook [`0xe80812D931526F9d85682A34673c190797bD68c0`](https://etherscan.io/address/0xe80812D931526F9d85682A34673c190797bD68c0) (**Etherscan `Pass - Verified` + Sourcify Verified**) — 1-tx DAO Split-Book Vault launcher with multi-tenant keeper isolation |
| **Canonical `ETH(0)/USDC` `PoolId` (`ts=10`)** | `0x926062d8c7bf7ecaf7bc63af31e3d4c5f524e578f9fb76c2c6946b56ac113dcd` |
| **Static Opcode / Anti-Quote-Spoofing Audit** | **`GASPRICE = 0`, `BASEFEE = 0`, `ORIGIN = 0`, `COINBASE = 0`, `DELEGATECALL = 0`, `CREATE = 0`, `SELFDESTRUCT = 0`** — **provable `0-wei` `eth_call == live_tx` parity across all gas prices (`0..500 gwei`)** |
| **Permissionless Solver Discovery Proof** | Discovered in **22m 24s (`+111` blocks)** after stripping `GASPRICE`/`BASEFEE` (`0` fills in 13h on v3.0 -> **`42` fills across `8` routers & `33` EOAs** on v3.1):<br>• First fill (`blk #26604338`): `tx 0x4e715b6597c421...` — `$90.02` at `22.73 bps` fee<br>• Top organic router: **`0x Protocol MainnetSettler`** (`0xd2666ef1...46f4`) — **`28` fills / `$1,982.19` (`62.38%` vol) / `+3.39 bps` 60s markout**<br>• Crash-defense Fill #42 (`blk #26631466`): `tx 0xf699ff64...dece9` — sold `0.3272 ETH` at `$1,423.35` (`17.01 bps` fee, `+7.37 bps` 60s markout) ahead of `-3.92%` ETH selloff |
| **Live Capital Efficiency & Zero-LVR Result** | `$510` real seed capital projecting **`$708k–$1.03M` combined two-sided depth**, **`88/88` autonomous live Mainnet zero-cost `slot0` teleports** (`0` reverts), **`+$0.90` (`+2.83 bps`) all-time 60s realized markout (`+3.40 bps` post-tuning, ZERO LVR)**, beating 50/50 HODL (`$501.03` vs `$500.00`) across a `-3.92%` ETH drawdown |

---

## Core Architectural Breakthroughs (Novel Contributions to Uniswap v4)

### 1. Sovereign Zero-Cost `slot0` Teleportation (`L == 0` Theorem)
Because `MizanDynamicFeeHook` gates `beforeAddLiquidity` to a single sovereign LP contract (killing 100% of JIT LP fee-sniping), burning the vault's active positions inside `PoolManager.unlock()` drops global pool liquidity across all ticks to **exact `L == 0`** transiently—even when **1,000 external ERC-4626 LPs hold `$50M+` in vault shares**. A `1`-wei `PoolManager.swap(..., sqrtPriceLimitX96: target)` then snaps `slot0` onto live fair price (strictly bounded on-chain within `±50 bps` of a 3-pool atomic median anchor: `v3 1bp`, `v3 5bp`, `CanonV4 5bp`) for **`0 wei` token slippage and `0` fees**, before atomically re-minting centered liquidity in the same callback.

### 2. Composite Dual-Wall Split-Book CLOB + Mandatory Anti-Eviction Dust Floor
Standard concentrated liquidity wastes up to 50%+ of capital whenever spot sits off tick-midpoint (`L = min(L_0, L_1)`). `MizanSplitBookManager` / `MizanSplitBookVault` decomposes LP capital into **three non-overlapping positions** inside vanilla `DYNAMIC_FEE_FLAG` Uniswap v4:
- **Core 10-tick Straddle `[lo, lo+10]`** right across live `slot0` + **Adjacent Overflow Wall** (`[lo-10, lo]` USDC or `[lo+10, lo+20]` ETH) → **99.5%+ dual-asset utilization** and **2× virtual depth per dollar** (`$510 → $1.02M` combined depth; `$5.1M → $8.67B` active depth).
- **Dynamic Volatility Air-Gap + `ZeroLivenessGapForbidden()`**: During CEX jump shocks, splits Bid & Ask across a 10-tick gap while **enforcing on-chain a microscopic liveness dust floor (`L = 1,000`, `< $0.000001`)** inside the gap so `StateView.getLiquidity(poolId)` stays strictly `> 0` 100% of the time (preventing router/indexer eviction while widening synthetic spreads with `0` reverts and `0` wei impact on real swaps).

### 3. 8-Layer Single-Slot Dynamic LVR Shield (`MizanDynamicFeeHook` v3.1)
Computes deterministic, `0-wei` `eth_call == live_tx` dynamic fees inside `beforeSwap` with zero `GASPRICE`/`BASEFEE` opcodes:
1. In-block **3-pool atomic anchor median guard** (`v3 1bp` + `v3 5bp` + `v4 extsload` `8k`-gas-capped staticcalls) closing `idx 0` `block.coinbase`-bribe snipers.
2. **5×5 Zero-Sqrt Cholesky covariance (`slot0Cov`)** + on-chain realized volatility EWMA (`slot3Oracle`).
3. **Size-convex quadratic fee curve** (`k * (|dx|/sideCap)^2`) keeping retail fills razor-tight (`~0.9–2.5 bps`) while taxing full-side toxic sweeps.
4. **EIP-1153 + block-scoped cross-tx SLAC soft 5% fee barrier** (prevents aggregator quote-ladder blacklisting; hard-revert reserved strictly for `>90%` drain).
5. **Self-exciting directional Hawkes flow toxicity + Directed Tier-1 BTC→ETH jump shield**.
6. **Zero-taker-fee `MODE_REBAL` inventory auto-rebalancing** (`0.50 bps` base on the overweight side with full stale-gap LVR shield intact, getting paid by routers to restore 50/50 inventory).

### 4. Non-Custodial ERC-4626 Pooled Vault (`MizanSplitBookVault.sol`) — Mainnet Fork-Proven at `$5.1M` TVL
Proven **`[PASS] 1/1`** in [`MizanSplitBookVaultFork.t.sol`](../contracts/test/MizanSplitBookVaultFork.t.sol) (`16,309 B` runtime) against our live verified v3.1 hook:
- **Zero-Tax Institutional Scale**: `$5.10M` pooled across 3 LPs → **`$8.67B` active `slot0` depth**, beating `CanonV4 5bp` on a **`$50,000` whale swap by `+0.637 ETH` (`+$925` / `+188.7 bps`)** while executing **`+30 bp` zero-cost `slot0` teleports for `0 wei`**.
- **Battle-Tested Security**:
  - Defeats `$100,000` ERC-4626 first-depositor donation inflation attack (`99.997%` victim NAV preserved).
  - Blocks same-block vault-share JIT across `redeemProRata()`, `redeem()`, and `transfer()` (`SameBlockWithdrawForbidden`).
  - **100% Non-Custodial**: `OWNER` has zero admin withdrawal over LP capital; LPs can ALWAYS execute zero-slippage `redeemProRata()` even when vault deposits are paused.
  - Strict High-Water-Mark performance fee (`<= 20%`, realized profit above HWM only; `0%` on principal/drawdowns, zero leverage/debt).

---

## Grant Milestones & Audit Scope

| Milestone | Deliverable | Verification Criteria | Target Timeline |
|---|---|---|---|
| **M1 — Formal Security Audit** | Full external audit (Areta / Spearbit / Trail of Bits) of `MizanDynamicFeeHook.sol` v3.1 + `MizanSplitBookVault.sol` + `MizanHookFactory.sol` + `MizanPhantomOmnibusHook.sol` v2 + `MizanDynamicMath.sol` | Zero critical/high findings; public audit report published | Weeks 1–4 |
| **M2 — Routing-API Allowlist & Open-Source SDK** | Merge `Uniswap/routing-api` allowlist PR; open-source Foundry + Rust Split-Book Teleportation SDK & Tycho DCI trace suite | Live routing via Uniswap Routing API, CoW/Tycho, & independent solvers | Weeks 5–6 |
| **M3 — Public Non-Custodial Vault & Multi-Chain Launch** | Deploy audited `MizanSplitBookVault` on Ethereum Mainnet + L2 (`Robinhood Chain` / Base / Unichain) with real-time public LVR-vs-Passive benchmark dashboard | `>= 30` days verified positive net LP APR outperforming passive v3/v4 pools | Weeks 7–10 |
