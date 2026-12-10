# Project MIZAN v2.1 — Local Linux/Foundry/Rust Deployment & Verification Playbook

## 1. Zero-Capital-Risk Milestone First: Native Rust Engine 2 (`rust_engine2/`)

Verify exact `$0.00e+00` IEEE-754 parity and sub-10 µs p95 latency across all 800 locked dev + holdout non-convex shocks:

```bash
cd rust_engine2
cargo test --release -- --nocapture
cargo run --release
```

Then connect `shadow_runner::ShadowTelemetry` to live Unichain / Base / HyperEVM block streams (`tycho-simulation` or direct RPC + `revm`) in **read-only shadow mode** (zero capital risk, zero inventory):
- Assert 0-wei parity between the piecewise-hyperbolic hook model and live `revm` execution traces on deployed Uniswap v4 hooks / Aggregator Hooks.
- Log `live_net_surplus_usd = revm_verified_gross_usd - actual_winning_builder_bid_usd` over 7 days to measure real live net profit after builder auctions before sending live transactions.

## 2. Mandatory Five-Trap Live-Fork Audit for `contracts/MizanV2Hook.sol`

Run the Foundry unit, fuzz (10,000 runs), and live fork tests against real `PoolManager` bytecode before depositing the $1,000 pure-spot canary:

```bash
# Local Cancun unit + 10k-run fuzz tests covering all 5 mainnet integration traps
forge test -vvv --gas-report

# Live fork checks on HyperEVM and Unichain (verifies HyperCore 0x808 spotPx non-empty return + EIP-1153 gas)
forge test -vvv --fork-url $HYPEREVM_RPC_URL
forge test -vvv --fork-url $UNICHAIN_RPC_URL
```

The five live-fork traps verified by `contracts/test/MizanV2Hook.t.sol`:
1. **`exactInput` vs `exactOutput` `BeforeSwapDelta` sign convention**: Rejects `amountSpecified >= 0` (`ExactOutputDisabledOnCanary`) and verifies `specifiedDelta = +amountIn`, `unspecifiedDelta = -amountOut`.
2. **Direct-transfer `balanceOf` griefing immunity**: Portfolio deviation `z` reads strictly from authenticated `internalBalances[5]`, never raw `IERC20.balanceOf(address(this))`.
3. **Cross-decimal precision (`6 <-> 8 <-> 18`) & HyperCore `8 - szDecimals` scaling**: Verified across `USDC (6) <-> cbBTC (8) <-> WETH (18)` on small $20–$100 swaps with strict maker-favoring floor rounding.
4. **EIP-1153 transient precompile caching + empty-bytes fail-closed guard**: Caches all 5 `spotPx` prices in transient storage on swap #1 so swaps #2..#N pay ~500 gas instead of ~10.5k gas; reverts cleanly if `returndatasize() < 32`.
5. **Router `eth_call` `tx.gasprice == 0` underflow protection + CREATE2 HookMiner**: Guards `tx.gasprice > block.basefee ? tx.gasprice - block.basefee : 0` and mines exact `BEFORE_SWAP_FLAG | BEFORE_SWAP_RETURNS_DELTA_FLAG` (`0x0088`) address suffix via `contracts/script/MineAndDeployMizan.s.sol`.
