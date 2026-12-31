#!/usr/bin/env bash
# Run from this folder with Python 3.11+ and no network or secrets.
set -euo pipefail
mkdir -p fixtures auction/fixtures stream/fixtures logs
(
    cd shadow
    sha256sum --quiet -c inputs.sha256
    python3 -m unittest
    python3 prism_run.py 2751 >../logs/prism.log
    python3 arc_run.py 2751 >../logs/arc.log
)
python3 audit21.py
if [[ ${1:-} == --evm ]]; then
    : "${CORE:?set CORE to an absolute @uniswap/v4-core 1.0.2 package directory}"
    mkdir -p auction/contracts/core
    for name in SwapMath FullMath SqrtPriceMath FixedPoint96 SafeCast UnsafeMath CustomRevert; do
        cp "$CORE/src/libraries/$name.sol" auction/contracts/core/
    done
    cp "$CORE/out/PoolManager.sol/PoolManager.json" stream/fixtures/
    (
        cd shadow
        python3 multi.py
        python3 dual.py
        python3 relay.py
        python3 prefix_run.py 1154 >../logs/prefix.log
        python3 recast_run.py >../logs/recast.log
        python3 area_vectors.py
        python3 verify_eth.py "$CORE" --forge "${FORGE:-forge}" --solc "${SOLC:-0.8.26}" >../logs/steps.log
    )
    bash local.sh auction >logs/kernels21.log
    (cd shadow; python3 stress_arc.py)
    python3 prism_matrix.py
    python3 arc_matrix.py
    cp stream/fixtures/arc10-won-new.bin stream/fixtures/10-won-new.bin
    bash local.sh stream >logs/manager.log
    python3 audit21.py
fi
