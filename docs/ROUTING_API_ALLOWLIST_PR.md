# `Uniswap/routing-api` PR Draft — Add Verified `MizanDynamicFeeHook` v3.1 (`0x0a2378aEfA91bd55aA1135A255839F173b47e8C0`) to Mainnet Allowlist

## Target File
`lib/util/hooksAddressesAllowlist.ts`

```ts
// ChainId.MAINNET
'0x0a2378aEfA91bd55aA1135A255839F173b47e8C0', // MizanDynamicFeeHook v3.1 (Pure Dynamic Fee, Zero BeforeSwapDelta, Zero GASPRICE/BASEFEE)
```

---

## PR Description (Ready to Paste on GitHub)

### Summary
Adds **`MizanDynamicFeeHook` v3.1** (`0x0a2378aEfA91bd55aA1135A255839F173b47e8C0`) on Ethereum Mainnet (`chainId: 1`) to `HOOKS_ADDRESSES_ALLOWLIST`.

`MizanDynamicFeeHook` is a pure `DYNAMIC_FEE_FLAG` (`0x800000`) dynamic-fee hook implementing in-block 3-pool anchor LVR protection, realized-volatility EWMA, and size-convex quadratic fees—with **zero `BeforeSwapDelta`**, **zero custom token accounting**, and **zero `GASPRICE`/`BASEFEE`/`ORIGIN`/`COINBASE` opcodes** in deployed bytecode.

### Anti-Quote-Spoofing & Safety Checklist (Post-Sept-2026 Policy)
- [x] **Verified Source Code**: Etherscan `Pass - Verified` (`https://etherscan.io/address/0x0a2378aEfA91bd55aA1135A255839F173b47e8C0`) **and** Sourcify Full Match.
- [x] **No `BeforeSwapDelta` / No Custom Accounting**: Hook permissions mask is `0x28C0` (`BEFORE_INITIALIZE | BEFORE_ADD_LIQUIDITY | BEFORE_SWAP | AFTER_SWAP`); `beforeSwapReturnDelta` and `afterSwapReturnDelta` are strictly `false`. Always returns `BeforeSwapDeltaLibrary.ZERO_DELTA`.
- [x] **Zero Quote-Spoofing / Zero Environment-Gated Opcodes**: Static disassembly of deployed runtime bytecode (`22,120 B`) confirms:
  - `GASPRICE`: **0**
  - `BASEFEE`: **0**
  - `ORIGIN`: **0**
  - `COINBASE`: **0**
  - `BLOCKHASH` / `PREVRANDAO`: **0**
  - `DELEGATECALL` / `CREATE` / `CREATE2` / `SELFDESTRUCT`: **0**
- [x] **Provable `0-wei` `eth_call == live_tx` Quote Parity**: `V4Quoter.quoteExactInputSingle` matches live `UniversalRouter` (`0x10 V4_SWAP`) execution to the exact wei across `0`, `50`, and `500 gwei` gas prices.
- [x] **Hard On-Chain Fee Bounds**: Returned `lpFeeOverride` is strictly clamped to `[10 pips, 50_000 pips]` (`[0.10 bps, 5.00%]`), strictly `< 1_000_000` (`OVERRIDE_FEE_FLAG` bit `0x400000` always set cleanly). Never reverts on quote ladders (`$50 → $5,000+` probes succeed cleanly via soft `5.00%` SLAC fee barrier).
- [x] **Bounded External Reads (Tycho DCI / revm Friendly)**: All 3 anchor reads (`v3 1bp`, `v3 5bp`, `v4 extsload`) use strictly read-only `staticcall` capped at `8,000` gas each with clean fail-safe handling and zero internal reverting subcalls.
- [x] **Live Ethereum Mainnet Production Receipts**:
  - PoolId (`ETH(0)/USDC`, `ts=10`): `0x926062d8c7bf7ecaf7bc63af31e3d4c5f524e578f9fb76c2c6946b56ac113dcd`
  - UniversalRouter swap receipt: `0x1cbb65b6927a...` (`blk #26604241`, `2.50 bps` fee)
  - Live external permissionless solver fills (**42 organic fills / `$3,177.69` vol / `8` routers / `0` reverts** — including **28 fills / `$1,982.19` routed organically by `0x Protocol MainnetSettler` `0xd2666ef1...46f4`**): e.g. `0x4e715b6597c421...` (`blk #26604338`), `0xad46f6cfce199c...` (`blk #26616806`), `0xf699ff649a5796...` (`blk #26631466`). Full 42-fill ledger: [`../PERFORMANCE.md`](../PERFORMANCE.md).
  - Sovereign Split-Book Manager (Etherscan + Sourcify Verified): `0x281caCf3b1c976884E23298bf108187d07680e8b` (enforces on-chain `ZeroLivenessGapForbidden()` ensuring `StateView.getLiquidity(poolId) > 0` 100% of the time).

### Verification Commands (Reproducible on Any Mainnet Fork)
```bash
forge test --match-contract "MizanDynamicFeeHook|MizanSplitBookFork|MizanSplitBookVaultFork" -vv
```
