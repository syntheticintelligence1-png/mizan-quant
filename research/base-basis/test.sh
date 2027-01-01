#!/usr/bin/env bash
# Offline integration tests against the production source, in a fresh project.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
: "${CORE:?Set CORE to an unpacked @uniswap/v4-core 1.0.2 package}"
pm="$CORE/out/PoolManager.sol/PoolManager.json"
python3 - "$pm" <<'PY'
import hashlib, pathlib, sys
if hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest() != "4dfd85cc5e4eeaa5ac2b30510baf003ac77954e6c661853469c0c65c37937a40":
    sys.exit("Unexpected PoolManager artifact. Use @uniswap/v4-core 1.0.2 from npm.")
PY
project=$(mktemp -d)
trap 'rm -rf -- "$project"' EXIT
mkdir -p "$project"/{contracts/libs,contracts/test,fixtures}
cp "$pm" "$project/fixtures/"
cp "$here"/foundry.toml "$project/"
cp "$here"/test/*.sol "$project/contracts/test/"
cp "$root"/contracts/{MizanOmnibusV3Hook,MizanDynamicFeeHook,MizanV2Hook}.sol "$project/contracts/"
cp "$root"/contracts/libs/{MizanDynamicMath,MizanSlotMath,Dividend,Shard,TicketMath,UsdTicket}.sol "$project/contracts/libs/"
cd "$project"
export MIP001_BASELINE=false
"${FORGE:-forge}" test --offline --use "${SOLC:-0.8.26}" -vv
