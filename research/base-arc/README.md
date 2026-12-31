# ArcWall for Base (8453)

This standalone research library takes an eligible exact-input quote, the protected fee floor and the funded one-sided wall. Apply all existing asset, time, oracle, protocol, bitmap, price and risk checks before considering the projection. One active interval, zero protocol fee and a valid original quote are required. This package has no production hook, private port, deployment or settlement code.

At equal continuous output the terminal square root scales by m/n descending or n/m ascending, where m is original net input and n is the proposed larger net input. Bound n at the tighter price limit or wall edge and round the proposed fee upward. For original liquidity L, starting root s and Q equal to 2^96, propose ceil(L A / (A+B)).

| Direction | A | B |
|---|---|---|
| Descending | m n s | (n−m) L Q |
| Ascending | m n Q | (n−m) L s |

Verify the result using v4 SwapMath. Keep the original quote on a payout mismatch, crossed limit or excessive drift. The terminal price can change even when the raw payout matches. Future fills, gas and LP rounding require independent evaluation.

Run `bash test.sh` from here with CORE set to the absolute @uniswap/v4-core 1.0.2 package directory, FORGE and SOLC set to the local executables. Solidity 0.8.26, Cancun. The four synthetic fixtures at tick 1000 reduce temporary liquidity by 85.85% to 88.85% at equal raw output. These are arithmetic tests. They provide no Base profit estimate.
