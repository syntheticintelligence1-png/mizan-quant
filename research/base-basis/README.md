# Base Singularity · MIP-001 Basis

Basis integrates the one-rival Bargain pricing path, the equal-output wall solver, bounded surplus pricing, deferred ERC-6909 conversions with balance checks, shorter liquidity walls, and a fixed-point inverse tick estimate corrected against the exact forward map. Only eligible direct WETH/AERO and WETH/TAO exact-input swaps use the rival projection. The existing risk floors apply before it. Pricing returns a scalar LP fee override.

## Offline tests

Use Foundry 1.7.1, local Solidity 0.8.26 and the unpacked npm package @uniswap/v4-core 1.0.2. From the repository root run

```bash
CORE=/absolute/path/to/node_modules/@uniswap/v4-core bash research/base-basis/test.sh
```

Set FORGE and SOLC to absolute executable paths if needed. The runner verifies the PoolManager artifact, copies the hook and tests to a temporary directory and runs six suites without an RPC. It does not change repository build settings.

## Engineering comparison

In comparison.json, main means 7e50e00ea270ea986b3cdd6685895f87e6e2af6b and review means Basis. A separate matched harness loaded both compiled images into identical local fixtures. Across 20 forced swaps the sum of unlock gas fell from 11,393,234 to 9,870,299. Deployment and exit costs are excluded from that sum. All 20 swaps returned less output to the trader. A router could select another venue. These synthetic observations cannot establish Base capture, net 60-second markout or gain versus holding.

## Release implications

The three-address constructor creates a dedicated immutable ArcWall solver. The public ABI and persistent layout match the reference. The tested build uses 24,560 runtime bytes, leaving 16 bytes under the limit. Recheck the final build before any deployment. The new initcode changes the CREATE2 address for the same factory and salt. Publishing this code leaves existing contracts and balances unchanged.
