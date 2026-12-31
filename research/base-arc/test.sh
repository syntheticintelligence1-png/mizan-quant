#!/usr/bin/env bash
set -euo pipefail
: "${CORE:?Absolute path to @uniswap/v4-core 1.0.2}"
mkdir -p contracts/core
for n in SwapMath FullMath SqrtPriceMath FixedPoint96 SafeCast UnsafeMath CustomRevert; do
    cp "$CORE/src/libraries/$n.sol" contracts/core/
done
"${FORGE:-forge}" test --offline --use "${SOLC:-0.8.26}" -vv
