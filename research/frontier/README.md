# MIZAN Ethereum research

This directory is an offline research snapshot. It has its own Solidity test projects and uses no production imports, signers, RPC connections or deployment scripts. All paths below are relative to this directory. The Ethereum data and continuation arithmetic are pinned to 3b5ce709dcca8a2c802e00e3dafbe1f95027424d. The Base hook and private Base experiments are outside this package.

## Arc

A physical reduction in liquidity can change a v4 settlement from net zero to an ERC-20 transfer. On the won tape, shrinking the second wall increased billed gas by 30,891. Arc keeps the funded wall unchanged and asks what the smaller wall would have paid. A single scalar fee reproduces that output up to pip rounding.

For a funded roll, subtract the lagged gas estimate rounded up in USDC micros from already accrued quote fees. Divide this residual by the largest completed USDC input in the history window and round down in pips. At that historical size, compute the payout with this charge added to the floor. Invert the payout at the unmodified floor for the minimum integer liquidity strictly inside the interval. Skip the transformation unless the resulting payout matches exactly.

For eligible smaller inputs on that same root and wall, project the virtual payout onto the greatest scalar fee that still pays at least the target. Keep the original quote if the withdrawable balances would fall in either asset at the quoted input. The virtual wall has no wallet. The ETH-in repair leg uses the open lot and one Simpson panel on the payout difference between full and compressed depth. Its integer allowance is the floor of (4 × half-lot gap + full-lot gap) / 6. This is a design choice for unknown split sizes. It approximates an average and does not assume an observed distribution. Credit-financed legs retain their prior terms.

At the won roll, 35,381 micros earned less 33,412 estimated left 1,969. The prior peak of 122,941,745 micros implied 16 pips. Virtual liquidity fell from 55,008,019,082,631,663 to 43,148,818,387,013,516. Both quotes paid 83,413,512,821,505,426 wei at that peak. The actual simulated fill selected 62 pips versus 50. No extra principal is counted as profit.

## Matched replay

Independent $5,200 wallets. The 42 historically won and 40 unwon ETH/USDC observations yield 33 and 30 decisions after sampling one order per block and an eight-block warmup. A joined replay overlaps both. The 10%, 5% and 2% grid policies use the same parent-block v3 1 bp, v3 5 bp and v4 5 bp observations. Historical fills label the input sets. The table shows simulated fills and a five-block proxy for 60 seconds. Inventory error is the mean absolute deviation in percentage points.

| 10% grid | Net USD | Net bp | End vs hold USD | Fills | Error pp | Gas incl. creation |
|---|---:|---:|---:|---:|---:|---:|
| Won Prism | −0.169182396 | −8.792014184 | 5.725434399 | 2 | 2.919216693 | 1,491,695 |
| Won Arc | −0.168001770 | −8.730659831 | 5.726572205 | 2 | 2.919207518 | 1,491,695 |
| Unwon Prism | 0.027118751 | 0.252975876 | 0.540886289 | 4 | 3.036621110 | 1,255,182 |
| Unwon Arc | 0.028291905 | 0.263919874 | 0.542059443 | 4 | 3.036615755 | 1,255,182 |

Arc improves net dollars, bp and end vs hold versus Prism on all nine paths. The joined replay and lagged won comparison still favor Stream on at least one metric. Bargain has operating-only measurements. At 10%, its won and unwon net USD were −0.465997313 and −0.127775924. On that basis Arc produced −0.086766567 and 0.106130897. See arc-audit.json for all comparisons, prices and timing sensitivities.

These are in-sample counterfactuals. Local manager gas includes 842,732 creation units in the fresh case. Taker gas prices proxy keeper prices. Router costs enter allocation separately. Charging 11,213 gas on each partial repair preserved the nine ledgers. The synthetic feed supplies selected fees for manager tests. This leaves live hook integration, keeper receipts, matched 30 bp pairs and out-of-sample profitability unverified. No production promotion.

## Reproduce offline

Use Python 3.11 or newer. Run from this folder in a disposable copy. The runner rewrites generated JSON and test fixtures.

- Run `bash replay.sh` for input hashes, Python tests, both ledgers and the paired audit using archived manager gas.
- Run `bash replay.sh --evm` to regenerate and measure the manager calls and compare selected swaps to core. Set CORE to the absolute directory of @uniswap/v4-core 1.0.2 including out/PoolManager.sol/PoolManager.json. Set FORGE and SOLC to absolute paths for Foundry 1.7.1 and solc 0.8.26 with Cancun. Gas snapshots depend on the build. The runner checks the frozen Prism reference.
- The historical gas controls, initial creation measurements, older selected-step fixtures and relay costs are frozen inputs. The live candidate and Prism paths are regenerated. The manager tests replay the wallet split, each cold call and redemption. The paired audit checks equal input fills, identical timing, fee floors, raw inventory, solvency and every gas refund.

## Research map

- shadow/research contains continuation, native grid, compact, envelope, activation, reserve, realized, lot, Bargain and coalition engines with their tests.
- shadow/research/coalition contains Dual, Relay, Prefix, Recast, Prism and Arc. The integer minimum-depth inverse is in depth.py. The queue separates completed observations from the current quote.
- auction contains the scalar fee kernels and differential tests. stream contains the isolated manager and opening arithmetic. history preserves the earlier Ethereum manager diffs for reference only.
- arc.json and prism.json record call costs and funding. The two audit files hold the full comparisons.
